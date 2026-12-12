{
  pkgs,
  lib,
  n2c,
  self,
  name,
  src,
}:

let
  ##############################################################################
  # 1. vendor-hash.nix handling
  #
  #  - Missing file -> explicit throw with a clear message, so this never
  #    fails as a confusing "path does not exist" error deep inside
  #    buildGoModule.
  #  - Wrong hash -> no special handling. Nix's normal fixed-output-derivation
  #    hash-mismatch failure already reports the correct hash to paste in;
  #    wrapping it would add nothing.
  #  - The file contains *just* a bare string literal, matching a pattern
  #    already used elsewhere outside this project.
  ##############################################################################
  vendorHashFile = src + "/vendor-hash.nix";
  vendorHash =
    if builtins.pathExists vendorHashFile then
      import vendorHashFile
    else
      throw ''
        operators/${name}: missing vendor-hash.nix.
        Run `nix build .#${name}-image` once with a placeholder
        (e.g. pkgs.lib.fakeHash), copy the reported expected hash into
        operators/${name}/vendor-hash.nix as a bare string, e.g.:

          "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
      '';

  ##############################################################################
  # 2. Go binary
  #
  # Each operator is its own Go module (own go.mod/go.sum), not a subpackage
  # of a shared module, so one operator's dependency bump never forces
  # re-pinning every other operator's vendorHash.
  #
  # makeOperatorBinary takes the target as an argument, because the same
  # source has to be built twice: once for whatever host is doing the build
  # (vet, CRDs/RBAC generation and a plain `nix build .#<name>-binary` all
  # stay native) and once for the container image, which is always Linux.
  # `goarch = null` means "this host's own platform and GOOS", leaving
  # buildGoModule's defaults completely untouched.
  #
  # WHY the Go toolchain's own cross-compilation instead of pkgsCross/binfmt:
  # the binary is pure Go and CGO_ENABLED=0 (see below), so the toolchain
  # emits a correct Linux ELF for amd64/arm64 while running at native speed
  # on ANY host — x86_64 or aarch64, Linux or darwin. No cross C toolchain,
  # no binfmt emulation, no second nixpkgs instantiation, and bit-identical
  # output regardless of which host ran the build.
  ##############################################################################
  makeOperatorBinary =
    pkgsArg: goarch:
    pkgsArg.buildGoModule {
      pname = name;
      version = "dev";
      inherit src;
      inherit vendorHash;
      subPackages = [ "cmd" ];

      # The image rootfs (see section 4) deliberately carries no libc and no
      # ELF interpreter, only a CA bundle — so the manager binary has to be
      # statically linked. CGO is on by default whenever a C toolchain is
      # present, and a cgo-enabled Go binary is dynamically linked: it needs
      # its PT_INTERP loader (e.g. /lib64/ld-linux-x86-64.so.2) plus libc at
      # runtime, which that rootfs does not have — execve then fails with the
      # misleading "no such file or directory", pointing at a binary that is
      # plainly there. CGO_ENABLED=0 emits a static binary instead. Nothing
      # here needs cgo: controller-runtime and the go-git/client-go stack the
      # operators pull in are pure Go, and Go's own DNS resolver is what a
      # container wants anyway. This is also how kubebuilder-style controller
      # images are built (static binary on a distroless-like rootfs). It is
      # also what makes the GOOS/GOARCH cross-build below possible at all:
      # cgo would need a real cross toolchain.
      #
      # WHY GOOS/GOARCH are NOT set here (they are exported in preBuild
      # instead, see below): buildGoModule rebuilds `env` right-biased on top
      # of whatever `env` this expression provides, i.e.
      #   env = args.env or { } // { inherit (go) GOOS GOARCH; ... }
      # (pinned nixpkgs, pkgs/build-support/go/module.nix:218-220), and the
      # `go` derivation's own env holds the *builder's* platform:
      #   inherit (stdenv.targetPlatform.go) GOOS GOARCH GOARM;
      # (same pin, pkgs/development/compilers/go/1.26.nix:69). Those entries
      # win, so GOOS/GOARCH placed here are silently replaced with the host's
      # — an aarch64-darwin Mac produced a Mach-O arm64 binary inside an image
      # whose manifest said amd64, and the pod died with ENOEXEC.
      # CGO_ENABLED survives the same merge only because it is read back out
      # of *this* env with `args.env.CGO_ENABLED or go.CGO_ENABLED`
      # (module.nix:225), which is why the static-link half of the pair did
      # apply. Nothing in env is safe to cross-compile with; the export point
      # has to be a shell hook, not a derivation attribute.
      env = {
        CGO_ENABLED = "0";
      };

      # deepcopy (zz_generated.deepcopy.go) is generated here at build time,
      # not committed to the source tree — controller-gen needs it to exist
      # before the module compiles (api/v1alpha1 types implement
      # runtime.Object via generated DeepCopyObject methods).
      nativeBuildInputs = [
        pkgsArg.kubernetes-controller-tools
        pkgsArg.go
      ];
      # The cross target is exported HERE, not in `env` above: by the time
      # buildPhase runs, the Go wrapper's host GOOS/GOARCH are already in the
      # environment (see the env note above). preBuild runs at the top of
      # buildPhase (module.nix:282) and the `go install` that compiles the
      # subPackages runs later in that same shell (module.nix:350), so an
      # export here is what the toolchain actually sees. Anything later than
      # preBuild would not be enough, and anything earlier (derivation env)
      # gets overwritten by module.nix:218-220.
      preBuild =
        lib.optionalString (goarch != null) ''
          # Linux regardless of the builder's OS: the image rootfs carries no
          # libc/ELF interpreter and no darwin loader, so this must be an ELF
          # for the node's architecture.
          export GOOS=linux
          export GOARCH=${goarch}
        ''
        + ''
          controller-gen object paths=./api/...
        '';

      # `go install` still writes into $GOPATH/bin/${GOOS}_${GOARCH}/, so the
      # binary shows up as $out/bin/<prefix>/cmd, where <prefix> comes from
      # the very GOOS/GOARCH values described above — i.e. bin/linux_${goarch}
      # once the preBuild export took effect, but some other pair (e.g.
      # darwin_arm64 on a Mac builder) if the target were ever lost again, and
      # it is not something this expression can assert at evaluation time.
      # buildGoModule performs that flattening itself only for a real cross
      # stdenv (`stdenv.hostPlatform != stdenv.buildPlatform`, module.nix:355-365),
      # which a GOOS/GOARCH-only build is not; its installPhase just copies
      # $GOPATH/bin wholesale into $out (module.nix:388-394). So flatten any
      # single-level subdirectory that holds the binary, then hard-fail if
      # bin/cmd is not there — the image entrypoint (section 4) is
      # ${imageBinary}/bin/cmd, and shipping an image whose entrypoint does
      # not exist fails only inside the cluster, as a misleading "no such file
      # or directory" or ENOEXEC. Failing here instead keeps that diagnosis
      # local to the build.
      postInstall = lib.optionalString (goarch != null) ''
        for dir in "$out"/bin/*/; do
          [ -d "$dir" ] || continue
          if [ -n "$(ls -A "$dir")" ]; then
            mv "$dir"* "$out/bin/"
          fi
          rmdir "$dir"
        done
        if ! [ -x "$out/bin/cmd" ]; then
          echo "mk-operator.nix: ERROR: no executable \$out/bin/cmd after flattening" \
            "the go install output directory (expected target linux/${goarch});" \
            "\$out/bin contains:" >&2
          ls -lR "$out/bin" >&2
          exit 1
        fi
      '';

      # buildGoModule's checkPhase runs `go test` — which would compile a
      # test binary for this target and then EXEC it. A GOARCH-forced build
      # is a Linux binary, and a darwin host cannot run it (nor can an
      # aarch64 host run amd64), so `doCheck` is off for those. The native
      # variant keeps buildGoModule's default.
      doCheck = goarch == null;

      # buildGoModule's internal goModules fixed-output derivation (which
      # runs `go mod vendor` to produce the vendor directory) inherits this
      # derivation's preBuild and env. On current nixpkgs, GOFLAGS (including
      # -mod=vendor) lives in env, so goModules runs with -mod=vendor set --
      # meaning the preBuild above would run controller-gen before `go mod
      # vendor` has populated vendor/, failing with "inconsistent vendoring".
      # Deepcopy generation has nothing to do with dependency vendoring, so
      # it is cleared here, scoped to just the goModules FOD.
      #
      # env is deliberately left alone: `go mod vendor` is
      # platform-independent — it collects the sources every build
      # configuration could need — and this derivation's env is now the same
      # `{ CGO_ENABLED = "0"; }` for every target (the cross target lives in
      # preBuild, which is cleared above, not in env). All targets therefore
      # share one goModules fixed-output derivation (module.nix:112,116: it
      # inherits env and preBuild from the final attrs), i.e. one
      # already-populated store path, instead of re-running `go mod vendor`
      # per target architecture.
      overrideModAttrs = _: {
        preBuild = "";
      };
    };

  binary = makeOperatorBinary pkgs null;

  ##############################################################################
  # 3. CRD + RBAC generation
  #
  # Depends on annotation discipline in the Go source: controller-gen reads
  # +kubebuilder:object:root / validation markers from
  # api/v1alpha1/*_types.go, and +kubebuilder:rbac:groups=...,verbs=...
  # markers directly on reconciler methods in
  # internal/controller/*_controller.go. If a reconciler starts touching a
  # new resource type without a corresponding marker, the generated RBAC is
  # silently incomplete — this is the one place "generation" depends on
  # someone remembering to annotate, not something Nix can catch on its own.
  #
  # The paths (./api/..., ./internal/controller/...) are a convention this
  # function hard-codes: every operator under operators/ must follow this
  # layout for generation to find anything.
  #
  # Unlike the `binary` derivation, these are plain stdenv.mkDerivations, not
  # buildGoModule — but controller-gen still needs to `go list`/load the
  # operator's packages to inspect types (e.g. to confirm the Function API
  # type satisfies runtime.Object once its generated DeepCopyObject method is
  # accounted for), which means a `go` binary *and* resolvable module
  # dependencies on GOPATH, not just the controller-gen binary. So each of
  # these derivations also:
  #   - carries `pkgs.go` in nativeBuildInputs (alongside controller-gen);
  #   - copies `binary.goModules` (the same vendor directory buildGoModule
  #     produces for the `binary` derivation above, keyed off the same
  #     go.sum/vendor-hash.nix) into ./vendor and makes it writable;
  #   - sets GOFLAGS=-mod=vendor and GOPROXY=off so `go` resolves
  #     dependencies from that vendor directory instead of trying (and
  #     failing, sandboxed) to hit the network;
  #   - sets HOME/GOCACHE under $TMPDIR, since the build sandbox has no
  #     writable $HOME for `go` to use otherwise.
  # This all depends on operators/${name}/vendor-hash.nix and go.sum being
  # correct and in sync with go.mod — if they're stale or placeholders, the
  # `binary` derivation (and so `binary.goModules`, and so these) fail
  # before getting anywhere near controller-gen.
  #
  # The `crds` derivation additionally runs `controller-gen object` (the
  # same deepcopy generation the `binary` derivation's preBuild does) before
  # `controller-gen crd`: controller-gen loads the whole package graph to
  # resolve CRD schemas, and the Function API type only satisfies
  # runtime.Object (and so type-checks) once its generated
  # DeepCopyObject method exists — without it, package loading itself fails
  # before `crd` generation ever runs.
  ##############################################################################
  crds = pkgs.stdenv.mkDerivation {
    name = "${name}-crds";
    inherit src;
    nativeBuildInputs = [
      pkgs.kubernetes-controller-tools
      pkgs.go
    ];
    buildPhase = ''
      runHook preBuild
      cp -r ${binary.goModules} vendor
      chmod -R u+w vendor
      export GOFLAGS=-mod=vendor
      export GOPROXY=off
      export HOME=$TMPDIR
      export GOCACHE=$TMPDIR/go-cache
      controller-gen object paths=./api/...
      controller-gen crd paths=./api/... output:crd:dir=$out
      runHook postBuild
    '';
    dontInstall = true;
  };

  rbac = pkgs.stdenv.mkDerivation {
    name = "${name}-rbac";
    inherit src;
    nativeBuildInputs = [
      pkgs.kubernetes-controller-tools
      pkgs.go
    ];
    buildPhase = ''
      runHook preBuild
      cp -r ${binary.goModules} vendor
      chmod -R u+w vendor
      export GOFLAGS=-mod=vendor
      export GOPROXY=off
      export HOME=$TMPDIR
      export GOCACHE=$TMPDIR/go-cache
      controller-gen rbac:roleName=${name} paths=./internal/controller/... output:rbac:dir=$out
      runHook postBuild
    '';
    dontInstall = true;
  };

  ##############################################################################
  # 3b. go vet
  #
  # `vet` is the build-time half of this flake's checks (see flake.nix):
  # `go vet ./...` over the whole module, run against the same vendored module
  # graph `crds`/`rbac` above use, so a compile error or a vet diagnostic fails
  # `nix build .#checks.<system>.agent-validate` — rather than only surfacing
  # when someone happens to run `go vet` by hand. Like `crds`/`rbac`, it is
  # wired up here (not in flake.nix) so that adding an operator directory
  # remains the only step needed to get it checked
  # (`checks.<system>.${name}-vet` is derived from the operator list).
  #
  # It follows the `crds` recipe exactly, for the reasons given in section 3
  # above: `go vet ./...` needs a `go` binary *and* resolvable module
  # dependencies on GOPATH, not just a compiler, so this is a plain
  # stdenv.mkDerivation that copies `binary.goModules` (the vendor directory
  # buildGoModule produces for `binary`, keyed off the same go.sum /
  # vendor-hash.nix) into ./vendor, makes it writable, and sets
  # GOFLAGS=-mod=vendor, GOPROXY=off, and HOME/GOCACHE under $TMPDIR so `go`
  # resolves dependencies from that vendor copy instead of trying (and
  # failing, sandboxed) to reach the network or write outside the build
  # sandbox.
  #
  # `controller-gen object` runs first for the same reason `crds` runs it
  # first: vet type-checks the whole package graph, and the api types only
  # satisfy runtime.Object (and so type-check) once their generated
  # DeepCopyObject methods exist. Without it, vet fails while loading packages
  # instead of reporting actual diagnostics.
  #
  # Unlike `crds`/`rbac`, this derivation has no useful output — it exists
  # only to fail when the operator does not vet cleanly — so `$out` is just
  # an empty marker directory (the same empty-output-marker trick the checks
  # aggregate in flake.nix uses).
  ##############################################################################
  vet = pkgs.stdenv.mkDerivation {
    name = "${name}-vet";
    inherit src;
    nativeBuildInputs = [
      pkgs.kubernetes-controller-tools
      pkgs.go
    ];
    buildPhase = ''
      runHook preBuild
      cp -r ${binary.goModules} vendor
      chmod -R u+w vendor
      export GOFLAGS=-mod=vendor
      export GOPROXY=off
      export HOME=$TMPDIR
      export GOCACHE=$TMPDIR/go-cache
      controller-gen object paths=./api/...
      go vet ./...
      mkdir -p $out
      runHook postBuild
    '';
    dontInstall = true;
  };

  ##############################################################################
  # 4. Image
  #
  # Publishing contract, mirroring the one nix/custom-images exposes (so the
  # release workflow's tag parsing, per-arch push and multi-arch index
  # assembly are the same machinery for both flake roots):
  #
  #   imageName  the GHCR repository this operator publishes to. Hardcoded
  #              to the same ghcr.io/aidanhilt/ namespace nix/custom-images
  #              uses; there is no per-operator override.
  #   imageTag   `<VERSION contents>-<system>`, e.g. 0.1.0-x86_64-linux for
  #              the amd64 image and 0.1.0-aarch64-linux for the arm64 one
  #              (see `tagForArch`/`systemForArch` below). The release
  #              workflow strips that known "-<system>" suffix to get the
  #              arch-less `<version>` tag the multi-arch index is published
  #              under, and refuses to publish if the two arches disagree.
  #   copyToRegistry
  #              provided by nix2container's own buildImage output, so CI
  #              needs no manually constructed push destination: skopeo copies
  #              the image JSON out of the store straight to imageName:imageTag.
  ##############################################################################

  # The chart's own version, and the base version every published artefact
  # derives from. `VERSION` (one bare semver literal, bumped by the operator's
  # cocogitto package bump hook — see sync-cog-packages) wins; without one the
  # tree's revision stands in, which keeps local builds working before an
  # operator has ever been released.
  #
  # VERSION is read as its first non-empty line rather than via fileContents:
  # a committed text file almost always ends with a newline, and carrying that
  # newline into `Chart.yaml`'s appVersion and into the image tag would produce
  # a tag no registry client can reference.
  versionFileContents =
    file:
    let
      lines = lib.filter (line: line != "") (lib.splitString "\n" (lib.fileContents file));
    in
    if lines == [ ] then
      throw "operators/${name}: ${toString file} is empty — it must hold a bare semver literal (e.g. 0.1.0)"
    else
      lib.head lines;

  hasVersionFile = builtins.pathExists (src + "/VERSION");

  chartVersion =
    if hasVersionFile then
      versionFileContents (src + "/VERSION")
    else
      self.shortRev or self.dirtyShortRev; # tree has uncommitted changes

  # Chart.yaml's `version` has to be valid semver or Helm refuses to package at
  # all, so unlike `appVersion` and the image tag it cannot fall back to a
  # revision hash. A tree with no VERSION therefore reports 0.0.0 ("nothing
  # released yet") while appVersion still carries the revision for provenance.
  # Any operator that is meant to be released has a VERSION — sync-cog-packages
  # hard-errors without one — so this only affects pre-release scaffolding.
  chartMetadataVersion = if hasVersionFile then chartVersion else "0.0.0";

  imageName = "ghcr.io/aidanhilt/${name}";

  # The `<system>` half of the per-arch tag convention. Keyed by the image's
  # TARGET architecture, deliberately not by the system it is evaluated in: an
  # operator image's value is host-independent (`makeOperatorBinary`
  # cross-compiles it with the Go toolchain, section 2), so
  # `packages.x86_64-linux.miura-image-arm64` and
  # `packages.aarch64-darwin.miura-image-arm64` are the same arm64 image and
  # must resolve to the same tag. That equality is what lets the release
  # workflow push both arches from a single x86_64 runner.
  systemForArch = {
    amd64 = "x86_64-linux";
    arm64 = "aarch64-linux";
  };

  tagForArch =
    goarch:
    if builtins.hasAttr goarch systemForArch then
      "${chartVersion}-${systemForArch.${goarch}}"
    else
      throw "operators/${name}: no release tag convention for GOARCH '${goarch}' (known: ${lib.concatStringsSep ", " (builtins.attrNames systemForArch)})";

  # One image per target architecture. Everything here is per-image because
  # the binary inside it is architecture-specific: GOOS is forced to linux
  # (see section 2) even when the host building it is a Mac, and the declared
  # `arch` is what goes into the image manifest — never the builder's own
  # architecture, which n2c would otherwise default to. A darwin host
  # therefore still produces a Linux image, just for its own GOARCH.
  #
  # The `layers` entry is the entrypoint-binary fix, not an optimization: the
  # pinned nix2container's buildImage only ever auto-includes copyToRoot paths
  # in a layer, and ignores store paths merely mentioned by `config` (that is
  # literally how its customization layer is built — `deps = [ configFile ]`,
  # `ignore = configFile`). So an entrypoint naming ${imageBinary}/bin/cmd
  # without a layer shipping that store path yields an image whose entrypoint
  # does not exist in its rootfs. buildLayer deps keep the full /nix/store
  # paths (only copyToRoot paths get their prefix stripped), which is exactly
  # what the entrypoint refers to, and pull in that binary's whole closure.
  #
  # The image rootfs carries a CA bundle because controllers do in-process
  # HTTPS (e.g. go-git ls-remote against github.com), which Go validates
  # against the system root pool; a bare n2c image has no CAs at all, so
  # every such call fails with "x509: certificate signed by unknown
  # authority" while the Kubernetes API client still works (it uses the
  # projected service-account ca.crt explicitly). SSL_CERT_FILE is set
  # because nixpkgs cacert only ships ca-bundle.crt, which is not one of the
  # paths Go probes by default on Linux; SSL_CERT_FILE is honoured first.
  # It points at the path cacert has AFTER copyToRoot strips its
  # /nix/store/<hash>- prefix (nix2container rewrites `^<store path>` to
  # nothing), i.e. /etc/ssl/certs/ca-bundle.crt inside the image — the
  # ${pkgs.cacert}/... store path itself does not exist there.
  makeOperatorImage =
    goarch:
    let
      imageBinary = makeOperatorBinary pkgs goarch;
      imageTag = tagForArch goarch;
    in
    n2c.buildImage {
      name = imageName;
      # `name` is the registry repository, and `tag` the per-arch tag; the two
      # together are what nix2container turns into its copyToRegistry
      # destination (docker://<name>:<tag>), which is the whole publishing
      # interface CI uses.
      tag = imageTag;
      layers = [
        (n2c.buildLayer { deps = [ imageBinary ]; })
      ];
      copyToRoot = [ pkgs.cacert ];
      # GOARCH names (amd64/arm64) are the OCI architecture names too.
      arch = goarch;
      config = {
        entrypoint = [ "${imageBinary}/bin/cmd" ];
        env = [ "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt" ];
      };
    }
    // {
      inherit imageName imageTag;
    };

  # `image` is this host's own architecture — on a Linux host that is the
  # single obvious image, and on a darwin host it is still a LINUX image (for
  # the Mac's architecture), never a darwin binary in a Linux image. The
  # explicit per-architecture packages are what the dev loop picks from,
  # based on the architecture of the node it is deploying to.
  image = makeOperatorImage pkgs.go.GOARCH;
  imageAmd64 = makeOperatorImage "amd64";
  imageArm64 = makeOperatorImage "arm64";

  ##############################################################################
  # 5. Chart assembly
  ##############################################################################
  hasOverrideChart = builtins.pathExists (src + "/chart");

  # Keys here are *owned* by the generated side (see the ownership note
  # below) — chart/values.yaml must never declare image.tag or
  # chart.version.
  #
  # image.tag defaults to the arch-less `chartVersion`, not to a per-arch
  # `imageTag`: the published per-arch manifests carry `-<system>`-suffixed
  # tags, and the `<version>` tag they are folded into (the multi-arch index
  # the release workflow assembles) is what a consumer should pull. This is
  # only a default — `--set-string` or an operator's own chart/values.yaml
  # overrides it.
  generatedValues = pkgs.writeText "${name}-generated-values.yaml" (
    builtins.toJSON {
      image = {
        tag = chartVersion;
      };
      chart = {
        version = chartVersion;
      };
    }
  );

  chart = pkgs.stdenv.mkDerivation {
    name = "${name}-chart";
    nativeBuildInputs = [
      pkgs.kubernetes-helm
      pkgs.yq-go
      pkgs.go
    ];
    unpackPhase = "true"; # no source archive to unpack — this derivation
    # assembles its output entirely from other
    # derivations plus the operator's own chart/ dir.
    buildPhase = ''
      runHook preBuild

      mkdir -p $out/crds $out/templates/generated

      # crds/ is copied verbatim, never templated. Helm treats this
      # directory specially: not run through the template engine, and
      # deliberately not touched by helm upgrade/uninstall.
      cp -r ${crds}/. $out/crds/

      # Generated Kubernetes objects (RBAC, manager Deployment) live under
      # templates/generated/, kept visually separate from hand-authored
      # templates so nobody mistakes one for the other. They use static
      # resource names rather than release-name-prefixed ones — an accepted
      # trade-off since each operator is installed once per cluster.
      cp ${rbac}/role.yaml $out/templates/generated/role.yaml
      cp ${./templates/manager.yaml} $out/templates/generated/manager.yaml

      ${lib.optionalString hasOverrideChart ''
        mkdir -p $out/templates
        cp -r ${src}/chart/templates/. $out/templates/
      ''}

      # Chart.yaml is never read from operators/${name}/chart/ — always
      # synthesized here. No per-operator Chart.yaml to maintain.
      #
      # `version` comes from VERSION (the same literal that sets appVersion,
      # the image tag and the pushed OCI chart tag), because the release
      # workflow helm-pushes this packaged chart to
      # oci://ghcr.io/aidanhilt/<name> and a chart whose version never moves
      # would collide with itself on the second release.
      cat > $out/Chart.yaml <<EOF
      apiVersion: v2
      name: ${name}
      version: ${chartMetadataVersion}
      appVersion: "${chartVersion}"
      EOF

      # values.yaml merge is structured around key *ownership*, not
      # merge-precedence. chart.version is always Nix-owned; image.tag is
      # a Nix-supplied default only (set here so the chart is installable
      # out of the box), which --set/--set-string or an operator's own
      # chart/values.yaml is free to override. Either way, operator
      # chart/values.yaml must never itself declare image.tag or
      # chart.version — this never has to depend on yq's left/right
      # precedence semantics to get correct behavior.
      yq eval-all 'select(fileIndex==0) * select(fileIndex==1)' \
        ${generatedValues} \
        ${if hasOverrideChart then "${src}/chart/values.yaml" else generatedValues} \
        > $out/values.yaml

      helm package $out --destination $out/packaged

      runHook postBuild
    '';
    installPhase = "true";
  };

in
{
  inherit
    binary
    crds
    rbac
    vet
    image
    imageAmd64
    imageArm64
    chart
    imageName
    ;
}
