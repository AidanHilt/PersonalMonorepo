{
  description = "Pi sandbox stack: nono (Landlock/Seatbelt)-based sandboxed Pi coding agent -- work profile, launcher, approval helper, ps/attach/stop/shell wrappers, and the nono-sandbox extension/skill";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";
    flake-utils.url = "github:numtide/flake-utils";

    # This stack flake -- not nix/mono-flake -- owns provisioning `pi` and
    # `nono` from plain nixpkgs-unstable.
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";

    scripts = {
      url = "github:aidanhilt/PersonalMonorepo/project-lockstep/agent-refactor?dir=nix/scripts";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    agent-skills = {
      url = "github:Kyure-A/agent-skills-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Build-time skill source: samber/cc-skills-golang, skills under skills/.
    # Not a flake: fetched as plain source, pinned by flake.lock.
    skills-golang = {
      url = "github:samber/cc-skills-golang";
      flake = false;
    };

    # Build-time skill source: LukasNiessen/kubernetes-skill, whose SKILL.md
    # sits at the repo root rather than under skills/.
    skills-kubernetes = {
      url = "github:LukasNiessen/kubernetes-skill";
      flake = false;
    };

    # Build-time skill source: michalzubkowicz/nixos-management-skill, whose
    # skill directory is nixos-managing/ one level below the repo root.
    skills-nixos = {
      url = "github:michalzubkowicz/nixos-management-skill";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      nixpkgs-unstable,
      flake-utils,
      scripts,
      agent-skills,
      skills-golang,
      skills-kubernetes,
      skills-nixos,
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = import nixpkgs {
          inherit system;
        };

        # Plain, un-overlaid nixpkgs-unstable. Only `nono` and
        # `pi-coding-agent` come from here; everything else stays on `nixpkgs`.
        pkgsUnstable = import nixpkgs-unstable {
          inherit system;
        };

        extraPackages = [
          pkgs.coreutils
          pkgs.bash-completion
        ];

        mkAppWithDrv =
          { drv }:
          flake-utils.lib.mkApp { inherit drv; }
          // {
            inherit drv;
          };

        # Checks live in checks/nix/, one module per subject, each a function of
        # `checkModuleArgs` returning an attrset of check name -> derivation for
        # `checks.<system>`. Discovery is a sorted directory listing, so the merge
        # order never depends on the filesystem, and a name produced by two
        # modules is an evaluation error rather than a silent last-one-wins.
        # Adding a check means adding a file there -- nothing here.
        checkModuleArgs = {
          inherit
            pkgs
            pkgsUnstable
            self
            system
            ;
        };

        checkModuleFiles = builtins.sort builtins.lessThan (
          builtins.attrNames (
            pkgs.lib.filterAttrs (name: type: type == "regular" && pkgs.lib.hasSuffix ".nix" name) (
              builtins.readDir ./checks/nix
            )
          )
        );

        # Host-side Go helpers: one directory per stdlib-only module under
        # helpers/. Discovery is a sorted directory listing, so the package set
        # never depends on the filesystem, and a directory that is not a Go
        # module is an evaluation error rather than a silently skipped helper.
        helperNames = builtins.sort builtins.lessThan (
          builtins.attrNames (
            pkgs.lib.filterAttrs (_name: type: type == "directory") (builtins.readDir ./helpers)
          )
        );

        # mkHelper NAME: the one build interface every discovered helper goes
        # through. A helper's package name is its directory name, so a
        # `nix build .#<helper>` output and the directory cannot drift apart.
        # Both helpers are stdlib-only (vendorHash = null) and their builds run
        # their own `go test ./...`.
        mkHelper =
          name:
          let
            src = ./helpers + "/${name}";
          in
          if !(builtins.pathExists (src + "/go.mod")) then
            throw "helpers/${name} is not a Go helper module: every directory under helpers/ needs a go.mod beside it"
          else
            pkgs.buildGoModule {
              pname = name;
              version = "0.1.0";
              inherit src;
              vendorHash = null;

              doCheck = true;
              checkPhase = ''
                runHook preCheck
                go test ./...
                runHook postCheck
              '';
            };

        helperPackages = pkgs.lib.genAttrs helperNames mkHelper;

        fixtureChecks = pkgs.lib.foldl' (
          merged: moduleFile:
          let
            produced = import (./checks/nix + "/${moduleFile}") checkModuleArgs;
          in
          pkgs.lib.foldl' (
            acc: checkName:
            if acc ? ${checkName} then
              throw "checks/nix/${moduleFile} redefines the check '${checkName}'; each check name may come from exactly one module"
            else
              acc // { ${checkName} = produced.${checkName}; }
          ) merged (builtins.attrNames produced)
        ) { } checkModuleFiles;

        aggregateCheck =
          pkgs.runCommand "aggregate-check"
            {
              buildInputs =
                builtins.attrValues self.packages.${system}
                ++ map (app: app.drv) (builtins.attrValues self.apps.${system})
                ++ builtins.attrValues fixtureChecks;
            }
            ''
              touch $out
            '';
      in
      {
        packages = {
          inherit (pkgsUnstable) nono pi-coding-agent;

          # Standalone, opt-in convenience path for pre-built npm/git extensions
          # (extra-extensions.nix, extensions/README.md). Not wired into any
          # profile build; consumed by the launcher at run time.
          pi-extra-extensions = import ./extra-extensions.nix { inherit pkgs; };

          # The same for the build-time pinned agent skills bundle
          # (extra-skills.nix).
          pi-extra-skills = import ./extra-skills.nix {
            inherit pkgs;
            agentSkills = agent-skills;
            skillsGolang = skills-golang;
            skillsKubernetes = skills-kubernetes;
            skillsNixos = skills-nixos;
          };

          # Host-side Go helpers, discovered under helpers/: the approval helper
          # (helpers/approval-helper) and the host-side launcher for
          # picrophone's macOS voice app (helpers/voice-launch-helper, started
          # only by a --voice foreground launch).
        }
        // helperPackages;

        apps = {
          start-agent = mkAppWithDrv {
            # TODO(scripts-lib): migrate to scripts.lib.mkScript (nix/scripts flake) so shared libs/#include can be used
            drv = pkgs.writeShellApplication {
              name = "start-agent";
              # lib-common.sh's share_grant/share_release use `setfacl` and `find`
              # on Linux; macOS's `chmod +a` equivalent needs no extra package.
              runtimeInputs = [
                pkgs.jq
                pkgs.git
                self.packages.${system}.approval-helper
                pkgs.coreutils
                pkgs.findutils
              ]
              ++ pkgs.lib.optionals pkgs.stdenv.isLinux [ pkgs.acl ];
              text = ''
                export PI_STACK_NONO_BIN=${pkgsUnstable.nono}/bin/nono
                export PI_STACK_PI_BIN=${pkgsUnstable.pi-coding-agent}/bin/pi
                export PI_STACK_JQ_BIN=${pkgs.jq}/bin/jq
                export PI_STACK_APPROVAL_HELPER_BIN=${self.packages.${system}.approval-helper}/bin/approval-helper
                export PI_STACK_VOICE_LAUNCH_HELPER_BIN=${
                  self.packages.${system}.voice-launch-helper
                }/bin/voice-launch-helper
                export PI_STACK_EXTRA_PKGS="${pkgs.lib.concatMapStringsSep " " (p: "${p}") extraPackages}"
                export PI_STACK_EXTRA_PATH="${pkgs.lib.makeBinPath extraPackages}"
              ''
              + builtins.readFile ./scripts/start-agent.sh;
            };
          };

          # nix run .#ps -> scripts/ps.sh: lists every live nono session. Every
          # session shares ONE nono XDG_STATE_HOME, so this is a single `nono ps`.
          ps = mkAppWithDrv {
            drv = pkgs.writeShellApplication {
              name = "pi-sandbox-ps";
              runtimeInputs = [
                pkgs.jq
                pkgs.coreutils
              ];
              text = ''
                export PI_STACK_NONO_BIN=${pkgsUnstable.nono}/bin/nono
              ''
              + builtins.readFile ./scripts/ps.sh;
            };
          };

          # nix run .#attach [-- <name>] -> scripts/attach.sh: attaches to an
          # existing session. <name> is optional when exactly one MAIN session is live.
          attach = mkAppWithDrv {
            drv = pkgs.writeShellApplication {
              name = "pi-sandbox-attach";
              runtimeInputs = [
                pkgs.jq
                pkgs.coreutils
              ];
              text = ''
                export PI_STACK_NONO_BIN=${pkgsUnstable.nono}/bin/nono
              ''
              + builtins.readFile ./scripts/attach.sh;
            };
          };

          # nix run .#stop [-- <name>] -> scripts/stop.sh: stops a run and
          # releases its live-shared paths. <name> is optional when exactly one
          # candidate (live session, or leftover crashed-launch bookkeeping)
          # exists.
          stop = mkAppWithDrv {
            drv = pkgs.writeShellApplication {
              name = "pi-sandbox-stop";
              # lib-common.sh's share_release undoes start-agent.sh's live file
              # sharing: `setfacl` plus `find` on Linux.
              runtimeInputs = [
                pkgs.jq
                pkgs.coreutils
                pkgs.findutils
              ]
              ++ pkgs.lib.optionals pkgs.stdenv.isLinux [ pkgs.acl ];
              text = ''
                export PI_STACK_NONO_BIN=${pkgsUnstable.nono}/bin/nono
              ''
              + builtins.readFile ./scripts/stop.sh;
            };
          };

          shell = mkAppWithDrv {
            drv = pkgs.writeShellApplication {
              name = "pi-sandbox-shell";
              # lib-common.sh's share_grant/share_release re-share this run's paths
              # and release them: `setfacl` plus `find` on Linux.
              runtimeInputs = [
                pkgs.jq
                pkgs.coreutils
                pkgs.findutils
                self.packages.${system}.approval-helper
              ]
              ++ pkgs.lib.optionals pkgs.stdenv.isLinux [ pkgs.acl ];
              text = ''
                export PI_STACK_NONO_BIN=${pkgsUnstable.nono}/bin/nono
                export PI_STACK_JQ_BIN=${pkgs.jq}/bin/jq
                export PI_STACK_APPROVAL_HELPER_BIN=${self.packages.${system}.approval-helper}/bin/approval-helper
                export PI_STACK_BASH_BIN=${pkgs.bashInteractive}/bin/bash
                export PI_STACK_EXTRA_PKGS="${pkgs.lib.concatMapStringsSep " " (p: "${p}") extraPackages}"
                export PI_STACK_EXTRA_PATH="${pkgs.lib.makeBinPath extraPackages}"
              ''
              + builtins.readFile ./scripts/shell.sh;
            };
          };

          gen-kubeconfig = mkAppWithDrv {
            # TODO(scripts-lib): migrate to scripts.lib.mkScript (nix/scripts flake) so shared libs/#include can be used
            drv = pkgs.writeShellApplication {
              name = "gen-kubeconfig";
              runtimeInputs = [
                pkgs.kubectl
                pkgs.jq
              ];
              text = builtins.readFile ./scripts/gen-kubeconfig.sh;
            };
          };

          # nix run .#update-pi-extensions -> refreshes extensions/package-lock.json
          # and fills in unset hashes in extensions/git-extensions.nix.
          # Requires network access.
          update-pi-extensions = mkAppWithDrv {
            # TODO(scripts-lib): migrate to scripts.lib.mkScript (nix/scripts flake) so shared libs/#include can be used
            drv = pkgs.writeShellApplication {
              name = "update-pi-extensions";
              runtimeInputs = [
                pkgs.nodejs-slim_24
                pkgs.nix-prefetch-github
                pkgs.nix
                pkgs.gnused
                pkgs.gnugrep
                pkgs.prefetch-npm-deps
              ];
              text = builtins.readFile ./scripts/update-pi-extensions.sh;
            };
          };
        };

        checks = fixtureChecks // {
          agent-validate = aggregateCheck;
        };

        devShells.default = pkgs.mkShell {
          # yq-go (mikefarah/yq) sits alongside jq, chosen over the Python-based
          # kislyuk/yq to avoid pulling Python into the environment.
          packages = [
            pkgs.nodejs-slim_24
            pkgs.jq
            pkgs.yq-go
            pkgs.kubectl
            scripts.packages.${system}.agent-plan-create
            scripts.packages.${system}.agent-validate
          ];
        };
      }
    );
}
