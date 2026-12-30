{
  description = "A very basic flake";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";

    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    home-manager = {
      url = "github:nix-community/home-manager/release-26.05";
    };

    nur.url = "github:nix-community/nur";

    personalMonorepo = {
      url = "github:aidanhilt/PersonalMonorepo/project-rockhard/backup-audit";
      flake = false;
    };

    scripts = {
      url = "github:aidanhilt/PersonalMonorepo/project-rockhard/backup-audit?dir=nix/scripts";
    };

    pf2tools-nix = {
      url = "github:aidanhilt/PersonalMonorepo/project-rockhard/backup-audit?dir=nix/pf2tools-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    comin = {
      url = "github:nlewo/comin";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    systems.url = "github:nix-systems/default";

    # Home Manager items
    nix-vscode-extensions = {
      url = "github:nix-community/nix-vscode-extensions";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    plasma-manager = {
      url = "github:nix-community/plasma-manager";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };

    # Linux-specific items
    wsl = {
      url = "github:nix-community/NixOS-WSL";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    disko = {
      url = "github:nix-community/disko/latest";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixos-lima = {
      url = "github:nixos-lima/nixos-lima/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-cachyos-kernel.url = "github:xddxdd/nix-cachyos-kernel/01ef07c1c8bc8d9db9c0c9c59a8fea701b7f5a34";

    nixpkgs-unstable.url = "github:nixos/nixpkgs/nixpkgs-unstable";

    # Darwin-specific items
    nixpkgs-darwin.url = "github:nixos/nixpkgs/nixpkgs-26.05-darwin";

    darwin = {
      url = "github:lnl7/nix-darwin/nix-darwin-26.05";
      inputs.nixpkgs.follows = "nixpkgs-darwin";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      darwin,
      ...
    }@inputs:
    let
      inherit (nixpkgs) lib;

      internalLib = import ./lib-internal/default.nix { inherit nixpkgs darwin inputs; };

      globals = {
        nixConfig = inputs.personalMonorepo + "/nix";
        personalMonorepoBranch = "project-rockhard/backup-audit";
        personalMonorepoURL = "https://github.com/AidanHilt/PersonalMonorepo";
      };

      allSystems = import inputs.systems;
      systems = nixpkgs.lib.filter (sys: builtins.pathExists (./machines + "/${sys}")) allSystems;

      # Lets us build extra pkg objects from inputs, to easily manage multiple pins
      extraPkgsInputs = {
        unstable = inputs.nixpkgs-unstable;
      };

      baseOverlays = [
        inputs.nur.overlays.default
        inputs.agenix.overlays.default
        inputs.nix-vscode-extensions.overlays.default
        inputs.nix-cachyos-kernel.overlays.default
        inputs.pf2tools-nix.overlays.default
      ];

      platformOverlays = {
        "aarch64-darwin" = [
          (self: super: { nodejs = super.nodejs_22; })
        ];
      };

      pkgsFor = internalLib.packages.genPkgsFor inputs.systems baseOverlays platformOverlays;
      extraPkgsFor = internalLib.packages.genExtraPkgsFor inputs.systems extraPkgsInputs;

      allConfigs = internalLib.configs.buildAllConfigs {
        inherit
          systems
          pkgsFor
          extraPkgsFor
          inputs
          globals
          ;
        machinesDir = ./machines;
        overlays = baseOverlays;
        inherit platformOverlays;
      };

      hostReport = builtins.toJSON (
        lib.mapAttrs (_hostname: hostConfig: hostConfig.config.system.build.toplevel.name) (
          allConfigs.nixosConfigurations // allConfigs.darwinConfigurations
        )
      );

      # The Application health customization body the staging cluster's ArgoCD
      # gets, sliced out of the bootstrap-manifest string in
      # modules/roles/nixos/server/staging-rke2.nix between the
      # `application-health: begin`/`end` comments it carries there, so the
      # staging-application-health fixture below runs the exact Lua the cluster
      # receives. The manifest's own indentation is left in place: Lua ignores
      # it.
      stagingApplicationHealthLua = lib.head (
        lib.splitString "-- application-health: end" (
          lib.last (
            lib.splitString "-- application-health: begin" (
              builtins.readFile ./modules/roles/nixos/server/staging-rke2.nix
            )
          )
        )
      );

      mkChecksForSystem =
        system:
        let
          pkgs = pkgsFor.${system};

          fixtureChecks = {
            host-evaluation = pkgs.runCommand "host-evaluation" { } ''
              mkdir -p $out
              echo ${lib.escapeShellArg hostReport} > $out/hosts.json
            '';

            # statix over the whole mono-flake Nix source tree, not just the
            # files a given change happens to touch. `templates/` is excluded:
            # those files are scaffolding with intentional `{{placeholder}}`
            # syntax, so they are not standalone valid Nix and statix cannot
            # parse them.
            statix =
              pkgs.runCommand "statix-check"
                {
                  nativeBuildInputs = [ pkgs.statix ];
                }
                ''
                  cd ${./.}
                  statix check --ignore 'templates/*' .
                  touch $out
                '';

            darwin-install-sh =
              pkgs.runCommand "darwin-install-sh-check"
                {
                  nativeBuildInputs = [
                    pkgs.bash
                    pkgs.shellcheck
                  ];
                }
                ''
                  bash -n ${./darwin-install.sh}
                  shellcheck --shell=bash --severity=error --exclude=SC2296,SC2066,SC1087 ${./darwin-install.sh}
                  touch $out
                '';

            lua-config =
              pkgs.runCommand "lua-config-check"
                {
                  nativeBuildInputs = [
                    pkgs.lua52Packages.luacheck
                    pkgs.stylua
                  ];
                }
                ''
                  cd ${./.}
                  stylua --check home-manager/config-files/*.lua
                  luacheck --no-color home-manager/config-files
                  touch $out
                '';

            # The staging cluster's ArgoCD Application health customization is
            # Lua embedded in the bootstrap-manifest string in
            # modules/roles/nixos/server/staging-rke2.nix, where nothing else in
            # this flake (or nix/scripts) would run it. This exercises the exact
            # body the cluster receives -- sliced out by
            # `stagingApplicationHealthLua` above -- against stub Applications:
            # an annotated child's reported health reaches the parent, an
            # unannotated one reports Healthy and keeps its own status.
            staging-application-health =
              pkgs.runCommand "staging-application-health-check" { nativeBuildInputs = [ pkgs.lua5_2 ]; }
                ''
                  cat > application-health.lua <<'LUA'
                  ${stagingApplicationHealthLua}
                  LUA
                  cat > cases.lua <<'LUA'
                  local chunk = assert(loadfile((...)))

                  local function health(application)
                    obj = application
                    return chunk()
                  end

                  local function annotation(value)
                    return { ["miura.io/wait-for-health"] = value }
                  end

                  local function annotated(status, message)
                    return {
                      metadata = { annotations = annotation("true") },
                      status = { health = { status = status, message = message } },
                    }
                  end

                  local off = "child health is not propagated to the parent Application"

                  -- name, argument, expected status, expected message
                  local cases = {
                    { "annotated child reports Progressing", annotated("Progressing", "waiting"), "Progressing", "waiting" },
                    { "annotated child reports Degraded", annotated("Degraded", "boom"), "Degraded", "boom" },
                    { "annotated child reports Healthy", annotated("Healthy", ""), "Healthy", "" },
                    {
                      "annotated child without a status",
                      { metadata = { annotations = annotation("true") } },
                      "Progressing",
                      "",
                    },
                    {
                      "annotated child without a health status",
                      { metadata = { annotations = annotation("true") }, status = { sync = { status = "Synced" } } },
                      "Progressing",
                      "",
                    },
                    {
                      "unannotated child reports Healthy to the parent",
                      { status = { health = { status = "Degraded", message = "boom" } } },
                      "Healthy",
                      off,
                    },
                    { "child without metadata", {}, "Healthy", off },
                    { "child without annotations", { metadata = {} }, "Healthy", off },
                    { "child opting out explicitly", { metadata = { annotations = annotation("false") } }, "Healthy", off },
                  }

                  local failures = 0
                  for _, case in ipairs(cases) do
                    local hs = health(case[2])
                    if hs.status ~= case[3] or hs.message ~= case[4] then
                      failures = failures + 1
                      print(
                        string.format(
                          "not ok - %s: want %s/%s, got %s/%s",
                          case[1],
                          case[3],
                          case[4],
                          tostring(hs.status),
                          tostring(hs.message)
                        )
                      )
                    else
                      print("ok - " .. case[1])
                    end
                  end

                  local child = { status = { health = { status = "Degraded" } } }
                  health(child)
                  if child.status.health.status ~= "Degraded" then
                    failures = failures + 1
                    print("not ok - unannotated child keeps its own reported health")
                  else
                    print("ok - unannotated child keeps its own reported health")
                  end

                  if failures > 0 then
                    print(string.format("%d case(s) failed", failures))
                    os.exit(1)
                  end
                  print("all cases passed")
                  LUA
                  lua cases.lua application-health.lua
                  touch $out
                '';

            # helmfmt is not in nixpkgs and is consumed via `callPackage`
            # rather than an overlay (see packages/helmfmt.nix), so nothing
            # else in this flake would realize it. Its per-system release
            # tarball hashes are only checked when the package is actually
            # fetched, which is what this fixture does.
            helmfmt = pkgs.callPackage ./packages/helmfmt.nix { };
          };

          # An empty-output marker derivation: the real work happens in
          # buildInputs, so `nix build .#checks.<system>.agent-validate` builds
          # (and therefore validates) every fixture above. The graph stays lazy
          # and acyclic -- fixtureChecks never reference `checks` or this
          # aggregate.
          aggregateCheck =
            pkgs.runCommand "aggregate-check"
              {
                buildInputs = builtins.attrValues fixtureChecks;
              }
              ''
                touch $out
              '';
        in
        fixtureChecks // { agent-validate = aggregateCheck; };

    in
    {
      inherit (allConfigs) darwinConfigurations nixosConfigurations;

      checks = lib.genAttrs systems mkChecksForSystem;
    };
}
