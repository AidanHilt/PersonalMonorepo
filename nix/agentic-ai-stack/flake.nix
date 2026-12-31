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

        # --- assembled shell apps ------------------------------------------
        # Every shell app is built from the stack's own include libraries under
        # scripts/libs/ (one directory per library, each holding a lib.sh),
        # through nix/scripts' exported assembler: a script's `#include <library>`
        # lines are resolved here, at build time, in dependency-first order, so
        # the shared shell code lives in one cohesive file per subject instead of
        # being copy-pasted between wrappers. The checkout copies of the scripts
        # are therefore not runnable on their own -- `nix run .#<app>` is the
        # entry point (the launcher reads gen-profile.sh, personas/ and the config
        # trees from the selected stack instance's own source at run time).
        # lib-common.sh sources the same library set for the standalone harnesses.
        stackLibraryDir = ./scripts/libs;

        # mkStackApp NAME PRELUDE RUNTIME-INPUTS SCRIPT: one
        # writeShellApplication whose body is PRELUDE (the store paths the app
        # is built against) followed by SCRIPT's assembled text. Any include
        # typo, cycle or duplicate function definition fails evaluation here.
        #
        # Every app exports PI_STACK_INSTANCE -- THIS flake's own source tree, so
        # exactly the stack directory the app was built from, under whatever name
        # it happens to be installed. scripts/libs/stack-paths reads every
        # stack-owned runtime resource from it (personas/, gen-profile.sh,
        # lib-common.sh, the `nix build <dir>#...` bundle references) and never
        # looks a checkout up in the repository, so nothing names a stack
        # directory and no launch depends on the working directory.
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

        # The stack's app DERIVATIONS, one entry per app: the aggregate below
        # builds every one of them, and `apps` exposes the same names as public
        # app definitions derived from these.
        stackApps = {
          start-agent = mkStackApp {
            name = "start-agent";
            # The share libraries use `setfacl` and `find` on Linux; macOS's
            # `chmod +a` equivalent needs no extra package.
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
              # The only two executables a persona's launch settings
              # (personas/<name>/launch.json) may run. Both are pinned here,
              # by store path, through Nix inputs: `cat` from coreutils and the
              # keepass retrieval helper from this flake's existing `scripts`
              # input (the leaf that owns it), so no hash is maintained by hand
              # and a configuration can never name another binary. `bin/cat` is
              # a symlink to coreutils' multi-call binary and the launcher runs
              # it exactly as given, because the applet is chosen from argv[0].
              export PI_STACK_CAT_BIN=${pkgs.coreutils}/bin/cat
              export PI_STACK_KEEPASS_RETRIEVE_SECRET_BIN=${
                scripts.packages.${system}.keepass-retrieve-secret
              }/bin/keepass-retrieve-secret
              export PI_STACK_EXTRA_PKGS="${pkgs.lib.concatMapStringsSep " " (p: "${p}") extraPackages}"
              export PI_STACK_EXTRA_PATH="${pkgs.lib.makeBinPath extraPackages}"
            '';
            script = ./scripts/start-agent.sh;
          };

          # nix run .#ps -> scripts/ps.sh: lists every live nono session. Every
          # session shares ONE nono XDG_STATE_HOME, so this is a single `nono ps`.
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

          # nix run .#attach [-- <name>] -> scripts/attach.sh: attaches to an
          # existing session. <name> is optional when exactly one MAIN session is live.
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

          # nix run .#stop [-- <name>] -> scripts/stop.sh: stops a run and
          # releases its live-shared paths. <name> is optional when exactly one
          # candidate (live session, or leftover crashed-launch bookkeeping)
          # exists.
          stop = mkStackApp {
            name = "pi-sandbox-stop";
            # The share library's share_release undoes start-agent.sh's live file
            # sharing: `setfacl` plus `find` on Linux.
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
            # The share library's share_grant/share_release re-share this run's
            # paths and release them: `setfacl` plus `find` on Linux.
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

          # nix run .#update-pi-extensions -> refreshes extensions/package-lock.json
          # and fills in unset hashes in extensions/git-extensions.nix.
          # Requires network access, and a writable checkout of the stack it edits
          # (it is not part of the launch path).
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

        # One public app per entry in `stackApps`, under the same name: flake-utils'
        # mkApp emits exactly the `type`/`program` pair `nix flake check` accepts,
        # and the derivation itself stays in `stackApps` -- carrying it here is what
        # makes `nix flake check` reject every app.
        apps = builtins.mapAttrs (_name: drv: flake-utils.lib.mkApp { inherit drv; }) stackApps;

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
