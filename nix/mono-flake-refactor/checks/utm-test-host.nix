{
  pkgs,
  lib,
  root,
  allConfigs,
  ...
}:
let
  report = import ../tests/utm-test-host.nix { inherit lib allConfigs; };

  script = root + "/darwin-install.sh";

  hostList = pkgs.writeText "utm-test-host-list.json" (
    builtins.toJSON [
      {
        type = "dir";
        name = "hyperion";
      }
      {
        type = "dir";
        name = "utm-macos-test";
      }
      {
        type = "dir";
        name = "work-macbook";
      }
    ]
  );
in
if report.problems != [ ] then
  throw "utm-test-host failed:\n  ${lib.concatStringsSep "\n  " report.problems}"
else
  pkgs.runCommand "utm-test-host-check"
    {
      nativeBuildInputs = [
        pkgs.bash
        pkgs.coreutils
        pkgs.git
        pkgs.jq
      ];
    }
    ''
      mkdir -p $out
      cat >$out/cases.json <<'JSON'
      ${builtins.toJSON report.cases}
      JSON

      cat >mock-curl <<'MOCK'
      #!${pkgs.bash}/bin/bash
      set -e
      url=""
      for arg in "$@"; do
        case "$arg" in
        -*) ;;
        *) url="$arg" ;;
        esac
      done
      case "$url" in
      *"$MOCK_EXPECT_PATH"*) cat "$MOCK_HOSTS_JSON" ;;
      *nixos.org/nix/install* | *Homebrew/install*) ;;
      *)
        echo "mock-curl: unexpected URL: $url" >&2
        exit 1
        ;;
      esac
      MOCK
      chmod +x mock-curl

      export MOCK_HOSTS_JSON=${hostList}

      run_installer() {
        DARWIN_INSTALL_DRY_RUN=1 \
          DARWIN_INSTALL_CURL=$PWD/mock-curl \
          DARWIN_INSTALL_JQ=${pkgs.jq}/bin/jq \
          bash ${script} "$@"
      }

      want_line() {
        if ! grep -qxF -- "$1" "$2"; then
          echo "utm-test-host-check: expected the line '$1' in $2:" >&2
          grep -n "" "$2" >&2 || true
          exit 1
        fi
      }

      want_text() {
        if ! grep -qF -- "$1" "$2"; then
          echo "utm-test-host-check: expected to find '$1' in $2:" >&2
          grep -n "" "$2" >&2 || true
          exit 1
        fi
      }

      want_status() {
        if [ "$1" -ne "$2" ]; then
          echo "utm-test-host-check: $3: expected exit $2, got $1:" >&2
          grep -n "" "$4" >&2 || true
          exit 1
        fi
      }

      export MOCK_EXPECT_PATH='contents/nix/mono-flake/machines/aarch64-darwin?ref=main'
      printf '1\n' | run_installer >default.out
      grep -qxF 'flake dir: nix/mono-flake' default.out
      grep -qxF 'branch: main' default.out
      grep -qxF 'host: hyperion' default.out
      grep -qxF 'reference: github:AidanHilt/PersonalMonorepo/main?dir=nix/mono-flake#hyperion' default.out
      if grep -q 'utm run:' default.out; then
        echo "a normal dry run planned a UTM run" >&2
        exit 1
      fi

      export MOCK_EXPECT_PATH='contents/nix/mono-flake/machines/aarch64-darwin?ref=utm-test'
      printf '2\n' | run_installer utm-test >branch.out
      grep -qxF 'flake dir: nix/mono-flake' branch.out
      grep -qxF 'reference: github:AidanHilt/PersonalMonorepo/utm-test?dir=nix/mono-flake#utm-macos-test' branch.out

      export MOCK_EXPECT_PATH='contents/nix/mono-flake-refactor/machines/aarch64-darwin?ref=utm-test'
      printf '3\n' | run_installer utm-test nix/mono-flake-refactor >refactor.out
      grep -qxF 'flake dir: nix/mono-flake-refactor' refactor.out
      grep -qxF 'host: work-macbook' refactor.out
      grep -qxF 'reference: github:AidanHilt/PersonalMonorepo/utm-test?dir=nix/mono-flake-refactor#work-macbook' refactor.out
      want_text '--extra-experimental-features nix-command flakes' refactor.out

      export MOCK_EXPECT_PATH='contents/nix/mono-flake-refactor/machines/aarch64-darwin?ref=project-rockhard/backup-audit'
      printf '2\n' | run_installer project-rockhard/backup-audit nix/mono-flake-refactor >slash-branch.out
      grep -qxF 'reference: github:AidanHilt/PersonalMonorepo/project-rockhard/backup-audit?dir=nix/mono-flake-refactor#utm-macos-test' slash-branch.out

      if printf '1\n' | run_installer 'bad?branch' >invalid-branch.out 2>&1; then
        echo "an invalid branch was accepted" >&2
        exit 1
      fi
      grep -qF 'invalid branch' invalid-branch.out

      if printf '1\n' | run_installer main '../secrets' >invalid-dir.out 2>&1; then
        echo "an invalid flake directory was accepted" >&2
        exit 1
      fi
      grep -qF 'invalid flake directory' invalid-dir.out

      # --- UTM test runs: the checkout is planned before anything runs -------

      echo "utm-test-host-check: UTM dry runs"
      export HOME=$PWD/utm-home
      mkdir -p "$HOME"

      export DARWIN_INSTALL_UTM_RUN_ID=run-1
      export MOCK_EXPECT_PATH='contents/nix/mono-flake-refactor/machines/aarch64-darwin?ref=utm-test'
      printf '2\n' | run_installer utm-test nix/mono-flake-refactor >utm-absent.out
      want_line 'host: utm-macos-test' utm-absent.out
      want_line 'utm run: run-1' utm-absent.out
      want_line "utm checkout: $HOME/PersonalMonorepo absent" utm-absent.out
      want_line 'utm finish: /run/current-system/sw/bin/utm-test-finish run-1' utm-absent.out

      export DARWIN_INSTALL_UTM_RUN_ID='../escape'
      if printf '2\n' | run_installer utm-test nix/mono-flake-refactor >utm-invalid-id.out 2>&1; then
        echo "an invalid UTM run id was accepted" >&2
        exit 1
      fi
      want_text 'invalid UTM run id' utm-invalid-id.out

      export DARWIN_INSTALL_UTM_RUN_ID=run-2
      if printf '1\n' | run_installer utm-test >utm-normal-flake.out 2>&1; then
        echo "a UTM run against the normal flake directory was accepted" >&2
        exit 1
      fi
      want_text 'requires the nix/mono-flake-refactor flake directory' utm-normal-flake.out

      mkdir -p "$HOME/PersonalMonorepo"
      export DARWIN_INSTALL_UTM_RUN_ID=run-3
      if printf '2\n' | run_installer utm-test nix/mono-flake-refactor >utm-conflict-dir.out 2>&1; then
        echo "a monorepo path that is not a checkout was accepted" >&2
        exit 1
      fi
      want_text 'not a git checkout' utm-conflict-dir.out
      rmdir "$HOME/PersonalMonorepo"

      export DARWIN_INSTALL_GIT=${pkgs.git}/bin/git
      git init -q -b other-branch "$HOME/PersonalMonorepo"
      git -C "$HOME/PersonalMonorepo" -c user.email=test@example.com -c user.name=test \
        commit -q --allow-empty -m init
      export DARWIN_INSTALL_UTM_RUN_ID=run-4
      if printf '2\n' | run_installer utm-test nix/mono-flake-refactor >utm-conflict-branch.out 2>&1; then
        echo "a checkout on another branch was accepted" >&2
        exit 1
      fi
      want_text 'cannot reuse' utm-conflict-branch.out
      want_text "on branch 'other-branch'" utm-conflict-branch.out

      git -C "$HOME/PersonalMonorepo" checkout -q -b utm-test
      printf '2\n' | run_installer utm-test nix/mono-flake-refactor >utm-reuse.out
      want_line "utm checkout: $HOME/PersonalMonorepo reuse" utm-reuse.out

      # --- the test-only finish wrapper, with finish-setup stubbed ----------

      echo "utm-test-host-check: finish wrapper"
      wrapper=${report.wrapper}/bin/utm-test-finish
      export STUB_LOG=$PWD/finish-stub.log
      mkdir -p finish-stubs finish-runs checkout
      cat >finish-stubs/finish-setup <<'FINISH'
      #!${pkgs.bash}/bin/bash
      printf '%s\n' "finish-setup $*" >>"$STUB_LOG"
      echo "finish-setup stub ran"
      exit "''${FINISH_EXIT:-0}"
      FINISH
      chmod +x finish-stubs/finish-setup

      finish_wrapper() {
        local stubbed_exit="$1"
        shift
        UTM_TEST_RUN_ROOT=$PWD/finish-runs \
          PERSONAL_MONOREPO_LOCATION=$PWD/checkout \
          FINISH_EXIT="$stubbed_exit" \
          PATH=$PWD/finish-stubs:$PATH \
          "$wrapper" "$@"
      }

      finish_wrapper 0 run-a >finish-success.out 2>&1 && status=0 || status=$?
      want_status "$status" 0 "the wrapper on a successful finish-setup" finish-success.out
      want_line 'finish-setup --no-reboot' finish-stub.log
      want_text 'finish-setup stub ran' finish-runs/run-a/finish-setup.log
      want_line 'completed=finish-setup' finish-runs/run-a/finish-setup.ok
      want_line 'run=run-a' finish-runs/run-a/finish-setup.ok
      want_line 'setup-succeeded' finish-runs/run-a/phase
      if [ "$(ls finish-runs/run-a | sort | tr '\n' ' ')" != "finish-setup.log finish-setup.ok phase " ]; then
        echo "the successful run left unexpected files: $(ls finish-runs/run-a)" >&2
        exit 1
      fi

      mkdir -p finish-runs/run-b
      echo "completed=finish-setup" >finish-runs/run-b/finish-setup.ok
      status=0
      finish_wrapper 7 run-b >finish-failure.out 2>&1 || status=$?
      want_status "$status" 7 "a failing finish-setup" finish-failure.out
      if [ -e finish-runs/run-b/finish-setup.ok ]; then
        echo "a failing run kept a success marker" >&2
        exit 1
      fi
      want_line 'setup-failed exit=7' finish-runs/run-b/phase
      want_text 'finish-setup exited 7' finish-failure.out

      status=0
      finish_wrapper 0 '../escape' >finish-invalid-id.out 2>&1 || status=$?
      want_status "$status" 2 "an invalid run id" finish-invalid-id.out
      want_text 'run id must be' finish-invalid-id.out
      if [ -e "$PWD/escape" ]; then
        echo "an invalid run id created a run directory" >&2
        exit 1
      fi

      status=0
      UTM_TEST_RUN_ROOT=$PWD/finish-runs \
        PERSONAL_MONOREPO_LOCATION=$PWD/missing-checkout \
        PATH=$PWD/finish-stubs:$PATH \
        "$wrapper" run-c >finish-no-checkout.out 2>&1 || status=$?
      want_status "$status" 1 "a missing checkout" finish-no-checkout.out
      want_text 'no monorepo checkout' finish-no-checkout.out
      if [ -e finish-runs/run-c ]; then
        echo "a missing checkout still created the run directory" >&2
        exit 1
      fi

      # --- the privileged rebuild, with sudo and nix both mocked --------------

      echo "utm-test-host-check: the darwin-rebuild invocation"
      cat >mock-sudo <<'SUDO'
      #!${pkgs.bash}/bin/bash
      set -e
      {
        printf 'call\n'
        for arg in "$@"; do
          printf 'arg %s\n' "$arg"
        done
      } >>"$MOCK_SUDO_LOG"
      SUDO
      chmod +x mock-sudo
      export MOCK_SUDO_LOG=$PWD/sudo.log

      last_sudo_call() {
        awk '{ if ($0 == "call") { block = "" } else { block = block $0 "\n" } } END { printf "%s", block }' "$MOCK_SUDO_LOG"
      }

      want_sudo_call() {
        local expected actual
        expected="$(printf '%s\n' "$@")"
        actual="$(last_sudo_call)"
        if [ "$actual" != "$expected" ]; then
          printf 'utm-test-host-check: the privileged call differs\nexpected:\n%s\nactual:\n%s\n' "$expected" "$actual" >&2
          exit 1
        fi
      }

      run_installer_live() {
        DARWIN_INSTALL_DRY_RUN=0 \
          DARWIN_INSTALL_CURL=$PWD/mock-curl \
          DARWIN_INSTALL_JQ=${pkgs.jq}/bin/jq \
          DARWIN_INSTALL_SUDO=$PWD/mock-sudo \
          DARWIN_INSTALL_UTM_RUN_ID= \
          bash ${script} "$@"
      }

      export HOME=$PWD/install-home
      mkdir -p "$HOME/Library/Application Support"
      export MOCK_EXPECT_PATH='contents/nix/mono-flake-refactor/machines/aarch64-darwin?ref=utm-test'
      printf '2\n' | run_installer_live utm-test nix/mono-flake-refactor >install.out
      want_text 'finish-setup' install.out
      if grep -q 'utm run:' install.out; then
        echo "an install without a run id planned a UTM run" >&2
        exit 1
      fi
      want_sudo_call \
        'arg /nix/var/nix/profiles/default/bin/nix' \
        'arg --extra-experimental-features' \
        'arg nix-command flakes' \
        'arg run' \
        'arg nix-darwin#darwin-rebuild' \
        'arg --' \
        'arg switch' \
        'arg --flake' \
        'arg github:AidanHilt/PersonalMonorepo/utm-test?dir=nix/mono-flake-refactor#utm-macos-test'

      cp ./*.out $out/
    ''
