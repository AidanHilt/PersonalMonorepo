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
