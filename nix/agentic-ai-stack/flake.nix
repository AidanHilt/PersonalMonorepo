{
  description = "Pi sandbox stack: nono (Landlock/Seatbelt)-based sandboxed Pi coding agent -- work profile, launcher, approval helper, ps/attach/stop/shell wrappers, and the nono-sandbox extension/skill";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";
    flake-utils.url = "github:numtide/flake-utils";

    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";

    scripts = {
      url = "path:../scripts";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    agent-skills = {
      url = "github:Kyure-A/agent-skills-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    skills-golang = {
      url = "github:samber/cc-skills-golang";
      flake = false;
    };

    skills-kubernetes = {
      url = "github:LukasNiessen/kubernetes-skill";
      flake = false;
    };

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

        pkgsUnstable = import nixpkgs-unstable {
          inherit system;
        };

        extraPackages = [
          pkgs.coreutils
          pkgs.bash-completion
        ];

        stackLibraryDir = ./scripts/libs;

        mkStackApp =
          {
            name,
            prelude ? "",
            runtimeInputs ? [ ],
            script,
          }:
          pkgs.writeShellApplication {
            inherit name runtimeInputs;
            text = ''
              export PI_STACK_INSTANCE=${self.outPath}
            ''
            + prelude
            + scripts.lib.assembleScript {
              inherit name;
              text = builtins.readFile script;
              customLibraryDir = stackLibraryDir;
            };
          };

        stackApps = {
          start-agent = mkStackApp {
            name = "start-agent";
            runtimeInputs = [
              pkgs.jq
              pkgs.git
              self.packages.${system}.approval-helper
              pkgs.coreutils
              pkgs.findutils
            ]
            ++ pkgs.lib.optionals pkgs.stdenv.isLinux [ pkgs.acl ];
            prelude = ''
              export PI_STACK_NONO_BIN=${pkgsUnstable.nono}/bin/nono
              export PI_STACK_PI_BIN=${pkgsUnstable.pi-coding-agent}/bin/pi
              export PI_STACK_JQ_BIN=${pkgs.jq}/bin/jq
              export PI_STACK_APPROVAL_HELPER_BIN=${self.packages.${system}.approval-helper}/bin/approval-helper
              export PI_STACK_VOICE_LAUNCH_HELPER_BIN=${
                self.packages.${system}.voice-launch-helper
              }/bin/voice-launch-helper
              export PI_STACK_SOUND_ALERT_HELPER_BIN=${
                self.packages.${system}.sound-alert-helper
              }/bin/sound-alert-helper
              export PI_STACK_CAT_BIN=${pkgs.coreutils}/bin/cat
              export PI_STACK_KEEPASS_RETRIEVE_SECRET_BIN=${
                scripts.packages.${system}.keepass-retrieve-secret
              }/bin/keepass-retrieve-secret
              export PI_STACK_EXTRA_PKGS="${pkgs.lib.concatMapStringsSep " " (p: "${p}") extraPackages}"
              export PI_STACK_EXTRA_PATH="${pkgs.lib.makeBinPath extraPackages}"
            '';
            script = ./scripts/start-agent.sh;
          };

          ps = mkStackApp {
            name = "pi-sandbox-ps";
            runtimeInputs = [
              pkgs.jq
              pkgs.coreutils
            ];
            prelude = ''
              export PI_STACK_NONO_BIN=${pkgsUnstable.nono}/bin/nono
            '';
            script = ./scripts/ps.sh;
          };

          attach = mkStackApp {
            name = "pi-sandbox-attach";
            runtimeInputs = [
              pkgs.jq
              pkgs.coreutils
            ];
            prelude = ''
              export PI_STACK_NONO_BIN=${pkgsUnstable.nono}/bin/nono
            '';
            script = ./scripts/attach.sh;
          };

          stop = mkStackApp {
            name = "pi-sandbox-stop";
            runtimeInputs = [
              pkgs.jq
              pkgs.coreutils
              pkgs.findutils
            ]
            ++ pkgs.lib.optionals pkgs.stdenv.isLinux [ pkgs.acl ];
            prelude = ''
              export PI_STACK_NONO_BIN=${pkgsUnstable.nono}/bin/nono
            '';
            script = ./scripts/stop.sh;
          };

          shell = mkStackApp {
            name = "pi-sandbox-shell";
            runtimeInputs = [
              pkgs.jq
              pkgs.coreutils
              pkgs.findutils
              self.packages.${system}.approval-helper
            ]
            ++ pkgs.lib.optionals pkgs.stdenv.isLinux [ pkgs.acl ];
            prelude = ''
              export PI_STACK_NONO_BIN=${pkgsUnstable.nono}/bin/nono
              export PI_STACK_JQ_BIN=${pkgs.jq}/bin/jq
              export PI_STACK_APPROVAL_HELPER_BIN=${self.packages.${system}.approval-helper}/bin/approval-helper
              export PI_STACK_BASH_BIN=${pkgs.bashInteractive}/bin/bash
              export PI_STACK_EXTRA_PKGS="${pkgs.lib.concatMapStringsSep " " (p: "${p}") extraPackages}"
              export PI_STACK_EXTRA_PATH="${pkgs.lib.makeBinPath extraPackages}"
            '';
            script = ./scripts/shell.sh;
          };

          gen-kubeconfig = mkStackApp {
            name = "gen-kubeconfig";
            runtimeInputs = [
              pkgs.kubectl
              pkgs.jq
            ];
            script = ./scripts/gen-kubeconfig.sh;
          };

          update-pi-extensions = mkStackApp {
            name = "update-pi-extensions";
            runtimeInputs = [
              pkgs.nodejs-slim_24
              pkgs.nix-prefetch-github
              pkgs.nix
              pkgs.gnused
              pkgs.gnugrep
              pkgs.prefetch-npm-deps
            ];
            script = ./scripts/update-pi-extensions.sh;
          };
        };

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

        helperNames = builtins.sort builtins.lessThan (
          builtins.attrNames (
            pkgs.lib.filterAttrs (_name: type: type == "directory") (builtins.readDir ./helpers)
          )
        );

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
                ++ builtins.attrValues stackApps
                ++ builtins.attrValues fixtureChecks;
            }
            ''
              touch $out
            '';
      in
      {
        packages = {
          inherit (pkgsUnstable) nono pi-coding-agent;

          pi-extra-extensions = import ./extra-extensions.nix { inherit pkgs; };

          pi-extra-skills = import ./extra-skills.nix {
            inherit pkgs;
            agentSkills = agent-skills;
            skillsGolang = skills-golang;
            skillsKubernetes = skills-kubernetes;
            skillsNixos = skills-nixos;
          };

        }
        // helperPackages;

        apps = builtins.mapAttrs (_name: drv: flake-utils.lib.mkApp { inherit drv; }) stackApps;

        checks = fixtureChecks // {
          agent-validate = aggregateCheck;
        };

        devShells.default = pkgs.mkShell {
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
