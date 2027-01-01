# Test-only completion wrapper for the UTM macOS VM: runs the interactive
# finish-setup in the calling Terminal session and records a per-run marker
# only once it exits successfully.
{
  pkgs,
  machine-config,
  ...
}:

let
  monorepoConstants = import ../roles/universal/_personal-monorepo-constants.nix {
    inherit machine-config;
  };
in
{
  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "utm-test-finish";
      runtimeInputs = [ pkgs.coreutils ];
      text = ''
        run_id=''${1:-}
        run_root="''${UTM_TEST_RUN_ROOT:-''${HOME:-}/utm-test-runs}"
        monorepo="''${PERSONAL_MONOREPO_LOCATION:-${monorepoConstants.variables.PERSONAL_MONOREPO_LOCATION}}"

        invalid_run_id() {
          printf 'utm-test-finish: usage: utm-test-finish <run-id>\n' >&2
          printf 'utm-test-finish: run id must be 1-64 characters of [A-Za-z0-9._-], got: %s\n' "$run_id" >&2
          exit 2
        }

        if [ "$#" -ne 1 ]; then
          invalid_run_id
        fi
        case "$run_id" in
        -* | . | .. | *..* | *[!A-Za-z0-9._-]*) invalid_run_id ;;
        esac
        if [ "''${#run_id}" -gt 64 ]; then
          invalid_run_id
        fi

        if [ ! -d "$monorepo" ]; then
          printf 'utm-test-finish: no monorepo checkout at %s\n' "$monorepo" >&2
          exit 1
        fi

        if ! command -v finish-setup >/dev/null; then
          printf 'utm-test-finish: finish-setup is not on PATH; start a run through darwin-install.sh so the activated profile is on PATH\n' >&2
          exit 1
        fi

        run_dir="$run_root/$run_id"
        log="$run_dir/finish-setup.log"
        marker="$run_dir/finish-setup.ok"
        phase="$run_dir/phase"

        set_phase() {
          printf '%s\n' "$1" >"$phase.tmp"
          mv "$phase.tmp" "$phase"
        }

        mkdir -p "$run_dir"
        rm -f "$marker"
        set_phase "setup-running"

        export PERSONAL_MONOREPO_LOCATION="$monorepo"

        status=0
        finish-setup --no-reboot 2>&1 | tee "$log" || status=$?

        if [ "$status" -ne 0 ]; then
          set_phase "setup-failed exit=$status"
          printf 'utm-test-finish: finish-setup exited %s, output in %s\n' "$status" "$log" >&2
          exit "$status"
        fi

        printf 'run=%s\ncompleted=finish-setup\n' "$run_id" >"$marker.tmp"
        mv "$marker.tmp" "$marker"
        set_phase "setup-succeeded"
        printf 'utm-test-finish: finish-setup succeeded, marker written to %s\n' "$marker"
      '';
    })
  ];
}
