#include stack-paths

# shellcheck disable=SC2329
stack_bin_path() {
  local env_var="$1" name="$2" value="${!1:-}"
  if [ -n "$value" ]; then
    printf '%s\n' "$value"
    return 0
  fi
  echo "warning: $env_var not set -- falling back to 'command -v $name' on this shell's PATH. Run via 'nix run .#<app>' for this to be set automatically." >&2
  command -v "$name" 2>/dev/null || {
    echo "error: required tool not found on PATH: $name" >&2
    return 1
  }
}

# shellcheck disable=SC2329
resolve_stack_bin() {
  local path
  path="$(stack_bin_path "$1" "$2")" || exit 1
  readlink -f "$path"
}

# shellcheck disable=SC2329
resolve_stack_bin_applet() {
  stack_bin_path "$1" "$2" || exit 1
}

# shellcheck disable=SC2329
helper_log_path() {
  local session_name="${1:?helper_log_path requires a SESSION_NAME}"
  mktemp "${TMPDIR:-/tmp}/pi-sandbox-helper-$session_name.XXXXXX"
}

# shellcheck disable=SC2329
start_approval_helper() {
  local info_file="${1:?start_approval_helper requires an INFO_FILE}"
  local log_file="${2:?start_approval_helper requires a LOG_FILE}"
  "$APPROVAL_HELPER_BIN" --ui auto --info-file "$info_file" --parent-pid "$$" \
    >/dev/null 2>>"$log_file" &
  # shellcheck disable=SC2034 # read by the launching script, not here
  HELPER_PID=$!
}

# shellcheck disable=SC2329
validate_run_name() {
  local name="$1"
  if ! [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "error: invalid run name: '$name' (must match ^[A-Za-z0-9._-]+\$)" >&2
    exit 1
  fi
  if [ "$name" = "." ] || [ "$name" = ".." ]; then
    echo "error: invalid run name: '$name'" >&2
    exit 1
  fi
}

# shellcheck disable=SC2329
require_run_dir() {
  local name="$1" run_dir
  validate_run_name "$name"
  run_dir="$SESSIONS_ROOT/$name"
  if [ ! -d "$run_dir" ]; then
    echo "error: no run named '$name' found under $SESSIONS_ROOT" >&2
    exit 1
  fi
  printf '%s\n' "$run_dir"
}

# shellcheck disable=SC2329
nono_state_dir() {
  case "$(uname -s)" in
  Darwin) printf '%s\n' "${PI_STACK_NONO_STATE_ROOT:-/Users/Shared/pi-nono-state}" ;;
  *) printf '%s\n' "${PI_STACK_NONO_STATE_ROOT:-/var/lib/pi/nono-xdg-state}" ;;
  esac
}

# shellcheck disable=SC2329
nono_state_wipe_preserving_audit() {
  local state_dir="${1:?nono_state_wipe_preserving_audit requires a STATE_DIR}"
  sudo -u pi test -d "$state_dir" || return 0
  if sudo -u pi test -d "$state_dir/nono/audit"; then
    sudo -u pi find "$state_dir" -mindepth 1 -maxdepth 1 ! -name nono -exec rm -rf -- {} +
    sudo -u pi find "$state_dir/nono" -mindepth 1 -maxdepth 1 ! -name audit -exec rm -rf -- {} +
  else
    sudo -u pi rm -rf -- "$state_dir"
  fi
}

# shellcheck disable=SC2329
nono_any_session_running() {
  local nono_bin="$1" state_dir="$2" output
  [ -d "$state_dir" ] || return 1
  output="$(sudo -u pi env XDG_STATE_HOME="$state_dir" "$nono_bin" ps 2>/dev/null)" || return 1
  [ -n "$output" ]
}

# shellcheck disable=SC2329
nono_list_live_sessions() {
  local nono_bin="$1" state_dir="$2"
  [ -d "$state_dir" ] || return 0
  sudo -u pi env XDG_STATE_HOME="$state_dir" "$nono_bin" ps 2>/dev/null |
    awk '{print $2}' | grep -E '^[A-Za-z0-9._-]+$' | grep -v "NAME" || true
}

# shellcheck disable=SC2329
nono_list_live_main_sessions() {
  local nono_bin="$1" state_dir="$2"
  nono_list_live_sessions "$nono_bin" "$state_dir" | grep -v -- '-shell$' || true
}

# shellcheck disable=SC2329
resolve_name_or_auto() {
  local name_arg="$1" nono_bin="$2" state_dir="$3"
  if [ -n "$name_arg" ]; then
    validate_run_name "$name_arg"
    printf '%s\n' "$name_arg"
    return 0
  fi
  local -a names=()
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    names+=("$line")
  done < <(nono_list_live_main_sessions "$nono_bin" "$state_dir")
  case "${#names[@]}" in
  0)
    echo "error: no name given and no live session found -- pass a name explicitly" >&2
    return 1
    ;;
  1)
    printf '%s\n' "${names[0]}"
    return 0
    ;;
  *)
    echo "error: no name given and ${#names[@]} live sessions found (${names[*]}) -- pass a name explicitly" >&2
    return 1
    ;;
  esac
}

# shellcheck disable=SC2329
resolve_ca_bundle() {
  local mode="${1:-}" candidate resolved
  for candidate in \
    "${PI_STACK_CA_BUNDLE:-}" \
    "${NIX_SSL_CERT_FILE:-}" \
    "${SSL_CERT_FILE:-}" \
    "/etc/ssl/certs/ca-certificates.crt" \
    "/etc/pki/tls/certs/ca-bundle.crt" \
    "/etc/ssl/cert.pem"; do
    [ -n "$candidate" ] || continue
    [ -f "$candidate" ] || continue
    resolved="$(realpath "$candidate")"
    if [ "$mode" != "dry-run" ]; then
      if ! sudo -u pi test -r "$resolved"; then
        echo "error: resolved CA bundle $resolved is not readable by the 'pi' user" >&2
        exit 1
      fi
    fi
    printf '%s\n' "$resolved"
    return 0
  done
  echo "error: no CA bundle found (checked \$PI_STACK_CA_BUNDLE, \$NIX_SSL_CERT_FILE, \$SSL_CERT_FILE, /etc/ssl/certs/ca-certificates.crt, /etc/pki/tls/certs/ca-bundle.crt, /etc/ssl/cert.pem) -- set PI_STACK_CA_BUNDLE explicitly to the bundle you want granted." >&2
  exit 1
}

# shellcheck disable=SC2329
resolve_shell_env_grants() {
  local f real sourced_path
  for f in /etc/profile /etc/bashrc; do
    [ -e "$f" ] || continue
    real="$(realpath -e "$f" 2>/dev/null)" || continue
    printf '%s\n' "$real"
    while IFS= read -r sourced_path; do
      [ -n "$sourced_path" ] || continue
      [ -e "$sourced_path" ] || continue
      realpath -e "$sourced_path" 2>/dev/null
    done < <(grep -oE '(^|[^#[:alnum:]_])(\.|source)[[:space:]]+[^[:space:]"'"'"';]+' "$f" 2>/dev/null | awk '{print $NF}')
  done
}

# shellcheck disable=SC2329
nono_session_running() {
  local nono_bin="$1" state_dir="$2" session_name="$3"
  [ -d "$state_dir" ] || return 1
  sudo -u pi env XDG_STATE_HOME="$state_dir" "$nono_bin" ps 2>/dev/null | grep -q "$session_name"
}
