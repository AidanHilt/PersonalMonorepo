{
  pkgs,
  lib,
  n2c,
  self,
  name,
  src,
}:

let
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
