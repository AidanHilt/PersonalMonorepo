{
  description = "Pi sandbox stack: nono (Landlock/Seatbelt)-based sandboxed Pi coding agent -- work profile, launcher, approval helper, ps/attach/stop/shell wrappers, and the nono-sandbox extension/skill";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";
    flake-utils.url = "github:numtide/flake-utils";

    # This stack flake -- not nix/mono-flake -- owns provisioning `pi` and
    # `nono`: plain nixpkgs-unstable, no overlay, >= 0.81.0.
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";

    scripts = {
      url = "github:aidanhilt/PersonalMonorepo/project-lockstep/operator-release-test-18?dir=nix/scripts";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    agent-skills = {
      url = "github:Kyure-A/agent-skills-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Build-time skill source: samber/cc-skills-golang, a collection of Go
    # skills under skills/. Not a flake -- fetched as plain source and
    # pinned by flake.lock like any other `flake = false` input.
    skills-golang = {
      url = "github:samber/cc-skills-golang";
      flake = false;
    };

    # Build-time skill source: LukasNiessen/kubernetes-skill. SKILL.md lives
    # at the repo root (alongside references/, docs/, etc.), not under a
    # skills/ subdirectory.
    skills-kubernetes = {
      url = "github:LukasNiessen/kubernetes-skill";
      flake = false;
    };

    # Build-time skill source: michalzubkowicz/nixos-management-skill. The
    # actual skill directory is nixos-managing/ one level below the repo
    # root.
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

        # Plain, un-overlaid nixpkgs-unstable -- see the nixpkgs-unstable
        # input comment above. Only `nono` and `pi-coding-agent` are drawn
        # from here; everything else in this flake stays on the pinned
        # `nixpkgs` (nixos-26.05) input.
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

        fixtureChecks = {
          # approval-helper's package build runs `go test ./...` (see its
          # doCheck/checkPhase above); this named check keeps that tested
          # derivation in the aggregate even if `packages` ever drops it.
          approval-helper-tests = self.packages.${system}.approval-helper;

          gen-profile-self-test =
            pkgs.runCommand "gen-profile-self-test"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gawk
                  pkgs.jq
                ];
              }
              ''
                set -eu
                mkdir -p work/home work/tmp
                export HOME="$PWD/work/home"
                export TMPDIR="$PWD/work/tmp"
                bash ${./scripts/gen-profile.sh} --self-test
                touch $out
              '';

          # A REAL profile generated from profiles/work.base.json through
          # scripts/gen-profile.sh in its Darwin/no-closure mode. That mode is
          # host-independent (no `nix-store -qR`, no host system profile) and
          # cheap, while the Linux closure-merge path is already covered by
          # gen-profile.sh's own --self-test above. The assertions below are
          # the security-sensitive invariants that must survive any future
          # edit to the base profile: they are what makes the
          # `nix --version` allow rule and the existing environment
          # protections meaningful fixture coverage instead of documentation.
          work-profile =
            pkgs.runCommand "work-profile-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gawk
                  pkgs.jq
                ];
              }
              ''
                set -eu
                mkdir -p work/home work/tmp
                export HOME="$PWD/work/home"
                export TMPDIR="$PWD/work/tmp"

                profile="$PWD/work/profile.json"
                bash ${./scripts/gen-profile.sh} \
                  --base ${./profiles/work.base.json} \
                  --out "$profile" \
                  --webhook-url "http://127.0.0.1:65535/work-profile-check-token" \
                  --workdir "$PWD/work/workdir" \
                  --os darwin

                fail() {
                  echo "work-profile-check FAIL: $*" >&2
                  exit 1
                }

                jq empty "$profile" || fail "generated profile is not valid JSON"

                sb='.command_policies.commands.nix.from.session.sandbox'
                cmds='.command_policies.commands'

                # 1. The mediated `nix` command runs with its own scratch HOME --
                #    never the payload's real pi home.
                got_home="$(jq -r "$sb.environment.set_vars.HOME" "$profile")"
                [ "$got_home" = "/tmp/pi-nix-home" ] ||
                  fail "nix sandbox HOME is '$got_home', expected '/tmp/pi-nix-home'"

                # 2. Dynamic worktree grants must stay LITERAL tokens: nono expands
                #    @git:toplevel/@git:common-dir itself at mediated-command launch.
                jq -e "$sb.fs_read | index(\"@git:toplevel\") != null" "$profile" >/dev/null ||
                  fail "@git:toplevel is missing from the nix sandbox fs_read"
                jq -e "$sb.fs_write | index(\"@git:toplevel\") != null" "$profile" >/dev/null ||
                  fail "@git:toplevel is missing from the nix sandbox fs_write"
                jq -e "$sb.fs_read | index(\"@git:common-dir\") != null" "$profile" >/dev/null ||
                  fail "@git:common-dir is missing from the nix sandbox fs_read"

                # 3. No part of the pi user's real home may be granted to the
                #    mediated nix command, directly or by descent.
                jq -e "$sb.fs_read + $sb.fs_write | map(select(. == \"/var/lib/pi\" or startswith(\"/var/lib/pi/\"))) | length == 0" "$profile" >/dev/null ||
                  fail "nix sandbox fs_read/fs_write grants /var/lib/pi or a descendant"

                # 4. Update/system-rebuild commands stay denied from the session.
                for cmd in update nixos-rebuild darwin-rebuild home-manager nix-env nix-channel; do
                  got="$(jq -r --arg c "$cmd" "$cmds | .[\$c].from.session // \"<missing>\"" "$profile")"
                  [ "$got" = "deny" ] ||
                    fail "command policy '$cmd' session mode is '$got', expected 'deny'"
                done

                # 5. The nix invocation allow list carries the exact prefix
                #    [--version] that agent-validate's read-only version probe
                #    needs (see IMPLEMENTERS.md, "Nix daemon access").
                jq -e "$cmds.nix.from.session.invocation_policy.allow | map(select(.argv.prefix == [\"--version\"])) | length == 1" "$profile" >/dev/null ||
                  fail "the nix invocation allow list is missing the exact prefix [\"--version\"]"

                touch $out
              '';

          dm-profile =
            pkgs.runCommand "dm-profile-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gawk
                  pkgs.jq
                ];
              }
              ''
                set -eu
                mkdir -p work/home work/tmp
                export HOME="$PWD/work/home"
                export TMPDIR="$PWD/work/tmp"

                profile="$PWD/work/profile.json"
                webhook_url="http://127.0.0.1:65535/dm-profile-check-token"
                bash ${./scripts/gen-profile.sh} \
                  --base ${./profiles/dm.base.json} \
                  --out "$profile" \
                  --webhook-url "$webhook_url" \
                  --workdir "$PWD/work/workdir" \
                  --os darwin

                fail() {
                  echo "dm-profile-check FAIL: $*" >&2
                  exit 1
                }

                jq empty "$profile" || fail "generated profile is not valid JSON"

                cmds='.command_policies.commands'

                # 1. No Nix daemon access at all -- there is no unix_socket
                #    grant, so nothing here can talk to the daemon through a
                #    socket even if a nix binary were reachable.
                jq -e '((.filesystem.unix_socket // []) | length) == 0' "$profile" >/dev/null ||
                  fail "the DM profile still grants filesystem.unix_socket"

                # 2. Exactly the six system-mutating commands, each deny-only,
                #    and NO mediated `nix` command policy (there is no socket
                #    to mediate it through, and the DM persona has no business
                #    evaluating flakes).
                jq -e --argjson want '["darwin-rebuild","home-manager","nix-channel","nix-env","nixos-rebuild","update"]' \
                  "$cmds | keys | sort == \$want" "$profile" >/dev/null ||
                  fail "command_policies.commands is not exactly the six deny-only system commands"
                jq -e "$cmds | has(\"nix\") | not" "$profile" >/dev/null ||
                  fail "the DM profile carries a mediated 'nix' command policy"
                for cmd in update nixos-rebuild darwin-rebuild home-manager nix-env nix-channel; do
                  got="$(jq -r --arg c "$cmd" "$cmds | .[\$c].from.session // \"<missing>\"" "$profile")"
                  [ "$got" = "deny" ] ||
                    fail "command policy '$cmd' session mode is '$got', expected 'deny'"
                done

                # 3. Egress is the PF2 reference sites plus the model/search
                #    providers -- no GitHub/Go/Nix-cache hosts, which the DM
                #    persona has no use for.
                for host in aonprd.com 2e.aonprd.com paizo.com; do
                  jq -e --arg h "$host" '.network.allow_domain | index($h) != null' "$profile" >/dev/null ||
                    fail "network.allow_domain is missing $host"
                done
                for host in github.com proxy.golang.org nix-community.cachix.org; do
                  jq -e --arg h "$host" '(.network.allow_domain // []) | index($h) == null' "$profile" >/dev/null ||
                    fail "network.allow_domain still lists $host"
                done

                # 4. No Kubernetes API-server port grant (the work profile
                #    carries 6443 for kind; the DM profile has no cluster
                #    access and must not carry it by inheritance).
                jq -e '((.network.open_port // []) | index(6443)) == null' "$profile" >/dev/null ||
                  fail "network.open_port still grants 6443"

                # 5. No Go toolchain environment (no GOCACHE/GOPATH).
                jq -e '[.environment.allow_vars[] | select(startswith("GO"))] | length == 0' "$profile" >/dev/null ||
                  fail "environment.allow_vars still carries a GO* entry"

                # 6. The approval webhook placeholder was substituted with
                #    this check's own URL, everywhere it appears.
                jq -e '[.. | strings | select(contains("__APPROVAL_WEBHOOK_URL__"))] | length == 0' "$profile" >/dev/null ||
                  fail "the __APPROVAL_WEBHOOK_URL__ placeholder was not substituted"
                got_url="$(jq -r '.network.approval_backends.dialog.url' "$profile")"
                [ "$got_url" = "$webhook_url" ] ||
                  fail "approval webhook url is '$got_url', expected '$webhook_url'"

                touch $out
              '';
        };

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

          # Standalone, opt-in convenience path for pre-built npm/git
          # extensions (see extra-extensions.nix, extensions/README.md).
          # Not wired into any image/profile build here -- exposed only so
          # it's inspectable via `nix build .#pi-extra-extensions` /
          # `nix eval`. Consumed by the launcher at run time.
          pi-extra-extensions = import ./extra-extensions.nix { inherit pkgs; };

          # Standalone, opt-in convenience path for the build-time pinned
          # agent skills bundle (see extra-skills.nix). Same status as
          # pi-extra-extensions above.
          pi-extra-skills = import ./extra-skills.nix {
            inherit pkgs;
            agentSkills = agent-skills;
            skillsGolang = skills-golang;
            skillsKubernetes = skills-kubernetes;
            skillsNixos = skills-nixos;
          };

          # nix build .#approval-helper -> the host-side process
          # scripts/start-agent.sh starts before each `nono run`. Stdlib-only
          # Go (no go.sum), so vendorHash is null -- there is nothing to vendor.
          #
          # Its own `go test ./...` suite (approval-helper/main_test.go) runs
          # as part of the package build. The module is stdlib-only, so the
          # tests need no network. fixtureChecks below exposes this tested
          # package under its own check name so the
          # checks.<system>.agent-validate aggregate cannot silently drop the
          # test coverage if this package is ever removed from `packages`.
          approval-helper = pkgs.buildGoModule {
            pname = "approval-helper";
            version = "0.1.0";
            src = ./approval-helper;
            vendorHash = null;

            doCheck = true;
            checkPhase = ''
              runHook preCheck
              go test ./...
              runHook postCheck
            '';
          };
        };

        apps = {
          start-agent = mkAppWithDrv {
            # TODO(scripts-lib): migrate to scripts.lib.mkScript (nix/scripts flake) so shared libs/#include can be used
            drv = pkgs.writeShellApplication {
              name = "start-agent";
              # lib-common.sh's share_grant/share_release use `setfacl` on
              # Linux (POSIX ACLs) and `find` (ownership-normalization
              # sweep on release); macOS's `chmod +a` equivalent is plain
              # coreutils/system `chmod`, no extra package needed there.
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
                export PI_STACK_EXTRA_PKGS="${pkgs.lib.concatMapStringsSep " " (p: "${p}") extraPackages}"
                export PI_STACK_EXTRA_PATH="${pkgs.lib.makeBinPath extraPackages}"
              ''
              + builtins.readFile ./scripts/start-agent.sh;
            };
          };

          # nix run .#ps -> scripts/ps.sh: lists every live nono session --
          # every session in this stack now shares ONE nono XDG_STATE_HOME
          # (see lib-common.sh's nono_state_dir and IMPLEMENTERS.md's
          # "Single nono state dir" section), so this is a single `nono ps`
          # call, not a loop over per-run state dirs.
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

          # nix run .#attach [-- <name>] -> scripts/attach.sh: attaches to
          # pi's own TUI session for an existing run. <name> is optional
          # when exactly one MAIN session is live (see attach.sh --help).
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
          # releases its live-shared paths. <name> is optional when exactly
          # one candidate (live session, or leftover crashed-launch
          # bookkeeping dir) exists (see stop.sh --help).
          stop = mkAppWithDrv {
            drv = pkgs.writeShellApplication {
              name = "pi-sandbox-stop";
              # lib-common.sh's share_release (undoes start-agent.sh's
              # live file sharing) needs `setfacl` on Linux plus `find`
              # for its ownership-normalization sweep -- see
              # apps.start-agent's own comment above.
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

          # nix run .#shell [-- <name>] -> scripts/shell.sh: opens a
          # separate, interactive bash shell inside a nono sandbox for an
          # existing (or not-yet-started) run, with its own approval helper
          # (`nix run .#attach` attaches to pi's own TUI PTY instead, which
          # can't serve this purpose -- see shell.sh's header comment).
          # <name> is optional when exactly one MAIN session is live (not
          # available under --dry-run -- see shell.sh --help). Modelled on
          # apps.start-agent's wrapper shape, minus pi itself (this app never
          # runs `pi`, only a plain bash). PI_STACK_BASH_BIN comes from this
          # flake's own nixpkgs (pkgs.bashInteractive, NOT nixpkgs-unstable's
          # pi-coding-agent closure) -- see shell.sh's "bash path fallback" note.
          shell = mkAppWithDrv {
            drv = pkgs.writeShellApplication {
              name = "pi-sandbox-shell";
              # lib-common.sh's share_grant/share_release (re-shares the
              # run's workdir/--add/--clone paths for this shell's
              # lifetime, then releases them) need `setfacl` on Linux
              # plus `find` for the ownership-normalization sweep -- see
              # apps.start-agent's own comment above.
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
          # and fills in unset hashes in extensions/git-extensions.nix for the
          # extensions build pipeline (see extra-extensions.nix,
          # extensions/README.md). Requires network access.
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
          # yq-go (mikefarah/yq) sits alongside jq -- chosen over the
          # Python-based kislyuk/yq to avoid pulling Python into the
          # environment.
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
