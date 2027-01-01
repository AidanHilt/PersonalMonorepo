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

      export MOCK_EXPECT_PATH='contents/nix/mono-flake/machines/aarch64-darwin?ref=main'
      printf '1\n' | run_installer >default.out
      grep -qxF 'flake dir: nix/mono-flake' default.out
      grep -qxF 'branch: main' default.out
      grep -qxF 'host: hyperion' default.out
      grep -qxF 'reference: github:AidanHilt/PersonalMonorepo/main?dir=nix/mono-flake#hyperion' default.out

      export MOCK_EXPECT_PATH='contents/nix/mono-flake/machines/aarch64-darwin?ref=utm-test'
      printf '2\n' | run_installer utm-test >branch.out
      grep -qxF 'flake dir: nix/mono-flake' branch.out
      grep -qxF 'reference: github:AidanHilt/PersonalMonorepo/utm-test?dir=nix/mono-flake#utm-macos-test' branch.out

      export MOCK_EXPECT_PATH='contents/nix/mono-flake-refactor/machines/aarch64-darwin?ref=utm-test'
      printf '3\n' | run_installer utm-test nix/mono-flake-refactor >refactor.out
      grep -qxF 'flake dir: nix/mono-flake-refactor' refactor.out
      grep -qxF 'host: work-macbook' refactor.out
      grep -qxF 'reference: github:AidanHilt/PersonalMonorepo/utm-test?dir=nix/mono-flake-refactor#work-macbook' refactor.out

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

      cp ./*.out $out/
    ''
