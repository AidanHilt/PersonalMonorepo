{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  codex-failover-router =
    pkgs.runCommand "codex-failover-router-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.nodejs_24
        ];
        router = ../../personas/work/agent/extensions/codex-failover-router/index.ts;
        routerTest = ../javascript/codex-failover-router.test.mjs;
      }
      ''
        set -eu
        work="$PWD/work"
        mkdir -p "$work"

        fail() {
          echo "codex-failover-router-check FAIL: $*" >&2
          exit 1
        }

        cp "$router" "$work/index.ts"
        cp "$routerTest" "$work/codex-failover-router.test.mjs"

        (cd "$work" && node --test codex-failover-router.test.mjs) ||
          fail "the failover router tests failed"

        grep -Fq 'const USAGE_LIMIT = /usage limit/i;' "$work/index.ts" ||
          fail "the router no longer matches the usage-limit family case-insensitively"

        touch $out
      '';
}
