{
  description = ''
    Discovers every operator under ./operators, and for each one produces a
    Go binary, generated CRDs, generated RBAC, a container image, and a
    fully valid Helm chart — with zero per-operator Nix code required.
    Adding a new operator means adding a directory; nothing here changes.
  '';

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    nix2container = {
      url = "github:nlewo/nix2container";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      nix2container,
    }:
    # Cross-system support was flagged as an open item in the spec but
    # explicitly requested ("please support x86_64- and aarch64-linux for
    # our systems") — implemented here via flake-utils rather than a single
    # hard-coded `system`.
    #
    # All FOUR systems carry the full output set (every per-operator package
    # plus `checks`), including the two darwin ones. That is possible because
    # operator images are cross-compiled by the Go toolchain itself
    # (GOOS=linux + GOARCH amd64/arm64 on top of an already CGO-free build;
    # see nix/mk-operator.nix section 2) instead of through pkgsCross or
    # binfmt: a mac can therefore build the Linux image a cluster node needs,
    # for either architecture, at native speed. Keeping one system-agnostic
    # output set — rather than a Linux set plus a darwin afterthought — also
    # means the `checks` aggregate below really exercises that cross-build on
    # a darwin host, and that `nix build .#<op>-image-<arch>` resolves from
    # any host.
    flake-utils.lib.eachSystem [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ] (
      system:
      let
        pkgs = import nixpkgs { inherit system; };
        inherit (pkgs) lib;
        n2c = nix2container.packages.${system}.nix2container;

        # go.mod presence is deliberately the *only* signal used to mark a
        # directory as an operator — no separate marker file that can drift
        # out of sync with reality.
        isOperatorDir =
          name: type: type == "directory" && builtins.pathExists (./operators + "/${name}/go.mod");

        operatorNames = builtins.attrNames (lib.filterAttrs isOperatorDir (builtins.readDir ./operators));

        mkOperator =
          name:
          import ./nix/mk-operator.nix {
            inherit
              pkgs
              lib
              n2c
              self
              name
              ;
            src = ./operators + "/${name}";
          };

        operators = lib.genAttrs operatorNames mkOperator;

        # `perOperatorPackages` is also this flake's publishing surface. Each
        # image package carries the attributes
        # `.github/workflows/release-versioned-package.yml` consumes, mirroring
        # the contract `nix/custom-images` already exposes (see
        # `nix/mk-operator.nix` section 4):
        #
        #   <name>-image-amd64.imageName   ghcr.io/aidanhilt/<name>
        #   <name>-image-amd64.imageTag    <VERSION contents>-x86_64-linux
        #   <name>-image-arm64.imageTag    <VERSION contents>-aarch64-linux
        #   <name>-image-<arch>.copyToRegistry
        #                                  nix2container's own push wrapper, so
        #                                  CI never constructs a destination
        #                                  by hand
        #
        # Because the images are host-independent in value (cross-compiled by
        # the Go toolchain, see `nix/mk-operator.nix` section 2) and the tag
        # suffix is derived from the image's target architecture rather than
        # from `system`, both arches can be pushed from one x86_64 runner by
        # evaluating them out of the same `packages.x86_64-linux` set.
        perOperatorPackages = lib.foldl' (
          acc: name:
          acc
          // {
            "${name}-binary" = operators.${name}.binary;
            "${name}-crds" = operators.${name}.crds;
            "${name}-rbac" = operators.${name}.rbac;
            # `image` is this host's architecture (on darwin it is still a
            # Linux image, for the Mac's architecture); the two suffixed ones
            # are explicit target architectures, which is what the dev loop
            # builds once it knows the architecture of the node it deploys to.
            # They exist on every system on purpose: on a mac, `-image-amd64`
            # is the only way to produce an image an x86 node can run.
            "${name}-image" = operators.${name}.image;
            "${name}-image-amd64" = operators.${name}.imageAmd64;
            "${name}-image-arm64" = operators.${name}.imageArm64;
            "${name}-chart" = operators.${name}.chart;
          }
        ) { } operatorNames;

        # n2c's `buildImage` output is a single `image-<name>.json` FILE, not
        # a directory, and stdenv's setup step sources every build input that
        # is a regular file (generic/setup.sh: `if [ -f "$pkg" ]; then
        # source "$pkg"` — a file input is indistinguishable from a setup
        # hook). Passing those JSONs straight to `buildInputs` therefore makes
        # bash try to execute the JSON, and the aggregate dies with a syntax
        # error from inside it (`version:: command not found`) before it can
        # prove anything. linkFarm wraps them in the ordinary directory-shaped
        # output stdenv expects while still forcing every image derivation to
        # build, so the aggregate's coverage is exactly what it was meant to
        # be.
        imagesCheck = pkgs.linkFarm "operator-images" (
          lib.concatMap (name: [
            {
              name = "${name}-image";
              path = operators.${name}.image;
            }
            {
              name = "${name}-image-amd64";
              path = operators.${name}.imageAmd64;
            }
            {
              name = "${name}-image-arm64";
              path = operators.${name}.imageArm64;
            }
          ]) operatorNames
        );

        # Everything in `perOperatorPackages` EXCEPT the three image attrs per
        # operator (`imagesCheck` above owns those), so the aggregate can put
        # these directly into `buildInputs` — all of them are directories.
        nonImagePackages = builtins.removeAttrs perOperatorPackages (
          lib.concatMap (name: [
            "${name}-image"
            "${name}-image-amd64"
            "${name}-image-arm64"
          ]) operatorNames
        );

        # One `go vet` check per operator, derived from the same operator
        # list as the packages — so a new operator directory is checked
        # without any change here. The derivation itself lives in
        # `nix/mk-operator.nix` ("3b. go vet"), because it needs the
        # `binary` derivation's vendored module graph.
        perOperatorChecks = lib.foldl' (
          acc: name:
          acc
          // {
            "${name}-vet" = operators.${name}.vet;
          }
        ) { } operatorNames;

        # statix over the whole flake source tree, not just the files a
        # change happens to touch. Every `.nix` file in this tree is a
        # standalone, parseable Nix file (`flake.nix`,
        # `nix/mk-operator.nix`, and each operator's `vendor-hash.nix`), so
        # unlike nix/mono-flake's equivalent fixture this one needs no
        # `--ignore`.
        statixCheck =
          pkgs.runCommand "statix-check"
            {
              nativeBuildInputs = [ pkgs.statix ];
            }
            ''
              cd ${./.}
              statix check .
              touch $out
            '';

        # Publishing-interface fixture. `.github/workflows/release-versioned-package.yml`
        # reads `imageName`/`imageTag` off each image package and runs the
        # image's own `copyToRegistry` wrapper (the same interface
        # nix/custom-images exposes). Nothing else in this flake would notice
        # if one of those attributes disappeared, so this forces their
        # evaluation — and builds the two wrapper scripts — as part of
        # `agent-validate`. It pushes nothing: copyToRegistry is a wrapper
        # script, and building it only writes that script into the store.
        publishInterfaceCheck =
          pkgs.runCommand "operator-publish-interface"
            {
              buildInputs = lib.concatMap (name: [
                operators.${name}.imageAmd64.copyToRegistry
                operators.${name}.imageArm64.copyToRegistry
              ]) operatorNames;
              imageNames = lib.concatMapStringsSep " " (name: operators.${name}.imageName) operatorNames;
              imageTags = lib.concatMapStringsSep " " (
                name: "${operators.${name}.imageAmd64.imageTag} ${operators.${name}.imageArm64.imageTag}"
              ) operatorNames;
            }
            ''
              echo "operator publishing interface OK"
              echo "  imageName: $imageNames"
              echo "  imageTag:  $imageTags"
              touch $out
            '';

        # An empty-output marker derivation: the real work happens in
        # buildInputs, so `nix build .#checks.<system>.agent-validate`
        # builds — and therefore validates — every per-operator package
        # (binaries, generated CRDs/RBAC, all three images, the chart), every
        # per-operator `go vet` check, and statix. `default`
        # (the image+chart linkFarm) is deliberately NOT a build input: it
        # only links outputs already covered above, so including it would
        # add no coverage. The graph stays lazy and acyclic — nothing above
        # ever references `checks` or this aggregate.
        #
        # This is ONE tier covering all four systems. Nothing in it is
        # Linux-only any more (images are cross-compiled, see the eachSystem
        # note above), so a darwin host gets real coverage of that
        # cross-compiled image build instead of a statix-only stand-in — and
        # `agent-validate`'s preflight of exactly this attribute is satisfied
        # on a Mac the same way it is on a Linux box.
        #
        # That ATTRIBUTE name is fixed by agent-validate's flake contract and
        # must stay `agent-validate`. The derivation it points at is
        # deliberately named `aggregate-check` instead, so it is never
        # confused with the `agent-validate` SCRIPT package from the
        # nix/scripts flake (the same convention as nix/mono-flake,
        # nix/scripts, and nix/agentic-ai-stack).
        aggregateCheck =
          pkgs.runCommand "aggregate-check"
            {
              buildInputs =
                builtins.attrValues nonImagePackages
                ++ builtins.attrValues perOperatorChecks
                ++ [
                  imagesCheck
                  statixCheck
                  publishInterfaceCheck
                ];
            }
            ''
              touch $out
            '';
      in
      {
        packages = perOperatorPackages // {
          # A host-native copy of nix2container's skopeo fork, which
          # understands the `nix:` transport over a locally-built image's
          # JSON output. It exists so a non-Linux host (e.g. this flake's
          # macOS dev-loop caller) can copy a Linux-built operator image out
          # of the Nix store without needing to execute any Linux-built
          # binary itself.
          skopeo-nix2container = nix2container.packages.${system}.skopeo-nix2container;

          # Convenience aggregate: `nix build` with no target builds every
          # operator's image + chart in one go. `image` is this host's own
          # architecture — use `-image-<arch>` to target a specific node.
          default = pkgs.linkFarm "all-operators" (
            lib.concatMap (name: [
              {
                name = "${name}-image";
                path = operators.${name}.image;
              }
              {
                name = "${name}-chart";
                path = operators.${name}.chart;
              }
            ]) operatorNames
          );
        };

        # `checks.<system>` — the contract agent-validate preflights (see the
        # aggregateCheck comment above), emitted identically for every system.
        # See IMPLEMENTERS.md "Checks".
        checks = perOperatorChecks // {
          statix = statixCheck;
          agent-validate = aggregateCheck;
        };
      }
    );
}
