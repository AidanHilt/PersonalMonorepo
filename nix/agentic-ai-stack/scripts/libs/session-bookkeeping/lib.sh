#include stack-paths
#include agent-dirs

# shellcheck disable=SC2329
profile_flag_write() {
  local run_dir="$1" flag="$2"
  printf '%s\n' "$flag" | sudo -u pi tee "$run_dir/profile-flag" >/dev/null
}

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
  # shellcheck disable=SC2024
  sudo -u pi tee "$run_dir/shared-paths" <"$tmp" >/dev/null
  rm -f "$tmp"
}

# shellcheck disable=SC2329
share_read_paths() {
  local run_dir="$1"
  sudo -u pi cat "$run_dir/shared-paths" 2>/dev/null || true
}

# shellcheck disable=SC2329
share_write_workdir_path() {
  local run_dir="$1" path="$2"
  printf '%s\n' "$path" | sudo -u pi tee "$run_dir/workdir-path" >/dev/null
}

# shellcheck disable=SC2329
share_read_workdir_path() {
  local run_dir="$1"
  sudo -u pi cat "$run_dir/workdir-path" 2>/dev/null || true
}
