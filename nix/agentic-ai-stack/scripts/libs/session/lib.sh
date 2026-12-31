#include stack-paths

# Session and process handling: PATH/tool resolution, run names, the single
# shared nono state dir, the session queries built on `nono ps`, the host CA
# bundle, and the host-side helper startup every launch path shares.

# stack_bin_path ENV_VAR NAME: the path ENV_VAR supplies for tool NAME exactly
# as configured, or -- with a warning -- the path NAME has on this shell's
# PATH. Nothing is resolved here; the two resolvers below decide that.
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

# resolve_stack_bin resolves $1's configured path for tool $2 to an absolute,
# symlink-free path: what a tool that must not be swapped by a later write
# wants.
# shellcheck disable=SC2329
resolve_stack_bin() {
  local path
  path="$(stack_bin_path "$1" "$2")" || exit 1
  readlink -f "$path"
}

# resolve_stack_bin_applet is resolve_stack_bin for a multi-call package's
# applet, and deliberately keeps the configured path unresolved: such a package
# ships ONE binary plus a symlink per applet named after it (coreutils'
# bin/cat -> coreutils) and picks the applet from argv[0], so `readlink -f`
# would run the package binary itself, which is no applet at all.
# shellcheck disable=SC2329
resolve_stack_bin_applet() {
  stack_bin_path "$1" "$2" || exit 1
}

# --- host-side helper startup -------------------------------------------
#
# The approval helper and the voice launch helper run OUTSIDE the sandbox as the
# invoking user, and neither writes to this process's stdout: the approval
# helper's stdout is its startup JSON, bearer token included, so it is discarded
# outright and never redirected into a log file. Diagnostics go to a
# per-launch log instead of the TUI whose terminal the payload owns.

# helper_log_path SESSION_NAME: a fresh, invoking-user-owned (mode 0600) log
# file for one launch's host-side helpers. Unique per launch, so concurrent
# sessions never append to each other's log, and never removed afterwards so a
# failed session's diagnostics can still be read.
# shellcheck disable=SC2329
helper_log_path() {
  local session_name="${1:?helper_log_path requires a SESSION_NAME}"
  mktemp "${TMPDIR:-/tmp}/pi-sandbox-helper-$session_name.XXXXXX"
}

# start_approval_helper INFO_FILE LOG_FILE: starts the approval helper in the
# background as a child of this process and sets the caller's HELPER_PID.
# Callers still poll INFO_FILE for the webhook URL; LOG_FILE only ever receives
# the helper's stderr.
# shellcheck disable=SC2329
start_approval_helper() {
  local info_file="${1:?start_approval_helper requires an INFO_FILE}"
  local log_file="${2:?start_approval_helper requires a LOG_FILE}"
  # fd 1 carries the startup JSON *and the bearer token*, so it is discarded
  # rather than logged; fd 2 is the helper's own diagnostics log.
  "$APPROVAL_HELPER_BIN" --ui auto --info-file "$info_file" --parent-pid "$$" \
    >/dev/null 2>>"$log_file" &
  # shellcheck disable=SC2034 # read by the launching script, not here
  HELPER_PID=$!
}

# validate_run_name rejects anything that could traverse out of $SESSIONS_ROOT
# ("..", "/", a leading "-").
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

# nono_state_dir: the ONE nono XDG_STATE_HOME every session of this stack
# shares, so `nono ps`/`nono stop`/the audit log see all of them at once.
# shellcheck disable=SC2329
nono_state_dir() {
  case "$(uname -s)" in
  Darwin) printf '%s\n' "${PI_STACK_NONO_STATE_ROOT:-/Users/Shared/pi-nono-state}" ;;
  *) printf '%s\n' "${PI_STACK_NONO_STATE_ROOT:-/var/lib/pi/nono-xdg-state}" ;;
  esac
}

# nono_state_wipe_preserving_audit STATE_DIR: clears the shared state dir,
# keeping its nono/audit subtree (the only part worth keeping).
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

# nono_list_live_main_sessions NONO_BIN STATE_DIR: live sessions minus any
# "<name>-shell" entries, for the no-name auto-select.
# shellcheck disable=SC2329
nono_list_live_main_sessions() {
  local nono_bin="$1" state_dir="$2"
  nono_list_live_sessions "$nono_bin" "$state_dir" | grep -v -- '-shell$' || true
}

# resolve_name_or_auto NAME_ARG NONO_BIN STATE_DIR: NAME_ARG when given
# (validated), otherwise the single live MAIN session, or a hard error.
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

# resolve_ca_bundle [MODE]: the host CA bundle the sandbox gets granted (its
# PARENT DIRECTORY, read-only) and pointed at via SSL_CERT_FILE/
# NIX_SSL_CERT_FILE/NODE_EXTRA_CA_CERTS. MODE=dry-run skips the `pi`-readability
# probe, which needs sudo.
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

# resolve_shell_env_grants: /etc/profile and /etc/bashrc plus whatever they
# source, resolved to their real, symlink-free targets, so a sandboxed shell
# can read the host's shell environment.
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
