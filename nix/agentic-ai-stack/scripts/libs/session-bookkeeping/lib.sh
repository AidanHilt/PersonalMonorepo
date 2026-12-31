#include stack-paths
#include agent-dirs

# Per-session bookkeeping under $SESSIONS_ROOT/<name>: which profile the run
# was launched with, and which host paths it has live-shared. Every file here
# is pi-owned, so reads run as `pi` and writes go through `sudo -u pi tee` (the
# invoking user never needs write access into a pi-owned tree).

# profile_flag_write RUN_DIR FLAG: records FLAG in RUN_DIR/profile-flag (as
# `pi`). Callers pass an already-validated flag.
# shellcheck disable=SC2329
profile_flag_write() {
  local run_dir="$1" flag="$2"
  printf '%s\n' "$flag" | sudo -u pi tee "$run_dir/profile-flag" >/dev/null
}

# profile_flag_read RUN_DIR: the profile the run was launched with, `work` when
# the file is absent (so a pre-existing run keeps behaving as it did).
# shellcheck disable=SC2329
profile_flag_read() {
  local run_dir="$1" flag
  flag="$(sudo -u pi cat "$run_dir/profile-flag" 2>/dev/null || true)"
  if [ -z "$flag" ]; then
    printf 'work\n'
    return 0
  fi
  if ! agent_dir_for "$flag" >/dev/null; then
    echo "error: $run_dir/profile-flag records an unknown profile: '$flag'" >&2
    exit 1
  fi
  printf '%s\n' "$flag"
}

# share_record_paths RUN_DIR PATH...: appends every PATH (deduped,
# order-preserving, one realpath per line) to RUN_DIR/shared-paths.
# shellcheck disable=SC2329
share_record_paths() {
  local run_dir="$1"
  shift
  local existing tmp
  tmp="$(mktemp)"
  existing="$(sudo -u pi cat "$run_dir/shared-paths" 2>/dev/null || true)"
  {
    [ -n "$existing" ] && printf '%s\n' "$existing"
    local p
    for p in "$@"; do printf '%s\n' "$p"; done
  } | awk '!seen[$0]++' >"$tmp"
  # The redirect runs as the invoking user, who owns $tmp; only `tee`'s write
  # to the pi-owned destination runs as `pi`.
  # shellcheck disable=SC2024
  sudo -u pi tee "$run_dir/shared-paths" <"$tmp" >/dev/null
  rm -f "$tmp"
}

# share_read_paths RUN_DIR: prints every path recorded in RUN_DIR/shared-paths,
# one per line (nothing if the file doesn't exist yet).
# shellcheck disable=SC2329
share_read_paths() {
  local run_dir="$1"
  sudo -u pi cat "$run_dir/shared-paths" 2>/dev/null || true
}

# share_write_workdir_path RUN_DIR PATH: records RUN_DIR's live-shared workdir
# path (as `pi`, same as shared-paths).
# shellcheck disable=SC2329
share_write_workdir_path() {
  local run_dir="$1" path="$2"
  printf '%s\n' "$path" | sudo -u pi tee "$run_dir/workdir-path" >/dev/null
}

# share_read_workdir_path RUN_DIR: prints RUN_DIR's recorded workdir path
# (empty if none -- callers must treat that as an error, not a default).
# shellcheck disable=SC2329
share_read_workdir_path() {
  local run_dir="$1"
  sudo -u pi cat "$run_dir/workdir-path" 2>/dev/null || true
}
