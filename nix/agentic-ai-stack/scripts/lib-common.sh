#!/usr/bin/env bash
# LARGE-FILE: This file exceeds 500 lines.
# lib-common.sh -- shared helpers for the session-wrapper scripts (ps.sh,
# attach.sh, stop.sh, shell.sh, start-agent.sh): stack-bin/path resolution, run
# names, the shared nono state dir, CA bundle resolution, per-profile agent
# dirs, and the live-file-sharing, git-env, helm-seeding and RUN_DIR
# bookkeeping helpers. Must be `source`d by a caller that has already run
# `set -euo pipefail` and defines PERSONAL_MONOREPO_LOCATION.
#
# shellcheck shell=bash

: "${PERSONAL_MONOREPO_LOCATION:?PERSONAL_MONOREPO_LOCATION must point at the monorepo checkout}"
# shellcheck disable=SC2034 # STACK_DIR is used by scripts that `source`
# this file, not by this file itself.
STACK_DIR="$PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack"

SESSIONS_ROOT="${PI_STACK_SESSIONS_ROOT:-/tmp/pi-sessions}"

# shellcheck disable=SC2034 # used by scripts that `source` this file
# (start-agent.sh, shell.sh), not by this file itself.
PI_USER_HOME="/var/lib/pi"

# shellcheck disable=SC2034 # used by scripts that `source` this file
NIX_COMMAND_HOME="/tmp/pi-nix-home"

# helm's config, cache and data dirs plus the repositories.yaml the launcher
# seeds. helm derives them from $HOME and insists on writing its config and
# index cache, which the sandbox's pi-owned home cannot usefully hold. Pinned
# to one fixed, shared pi-owned scratch root under /tmp instead. Both base
# profiles carry the SAME four values in `environment.set_vars`, injected after
# nono's allow_vars filtering, so the launcher neither exports nor
# allow-lists them. NOT overridable via env.
HELM_HOME_ROOT="/tmp/pi-helm"
# shellcheck disable=SC2034 # used by the scripts that `source` this file
# (start-agent.sh, shell.sh) and by the helm_* helpers below, not by this
# file itself.
HELM_CONFIG_HOME="$HELM_HOME_ROOT/config"
HELM_CACHE_HOME="$HELM_HOME_ROOT/cache"
HELM_DATA_HOME="$HELM_HOME_ROOT/data"
HELM_REPOSITORY_CONFIG="$HELM_CONFIG_HOME/repositories.yaml"

# This repository's helm charts, scanned at launch for Chart.lock files so
# helm_seed_repositories can derive the repository definitions those charts
# need.
# shellcheck disable=SC2034 # used by the scripts that `source` this file
# (start-agent.sh, shell.sh), not by this file itself.
HELM_CHARTS_DIR="$PERSONAL_MONOREPO_LOCATION/kubernetes/helm-charts"

# FIXED_PI_HOME holds the persistent per-profile PI_CODING_AGENT_DIR trees:
# FIXED_AGENT_DIR for work ($FIXED_PI_HOME/agent) and agent-dm for DM. Every
# session of a profile shares its profile's agent dir, whatever its --name, and
# no script ever deletes either (only adds/overwrites), which is what makes
# `pi --resume` work across launches. Both sit under FIXED_PI_HOME so the single
# --add "$FIXED_PI_HOME" grant covers either, and they share the one
# web-search.json. The layout mirrors pi's own default ($HOME/.pi/agent) under
# $PI_USER_HOME, an inference from pi's own defaults. NOT overridable via env.
FIXED_PI_HOME="/var/lib/pi/.pi"
# shellcheck disable=SC2034 # used by scripts that `source` this file
# (start-agent.sh, shell.sh), not by this file itself.
FIXED_AGENT_DIR="$FIXED_PI_HOME/agent"
# shellcheck disable=SC2034 # used by start-agent.sh, not by this file
# itself.
FIXED_WEB_SEARCH_FILE="$FIXED_PI_HOME/web-search.json"

# shellcheck disable=SC2329 # called from the scripts that `source` this file
agent_dir_for() {
  local profile="${1:?agent_dir_for requires a PROFILE}"
  case "$profile" in
  work) printf '%s\n' "$FIXED_AGENT_DIR" ;;
  dm) printf '%s\n' "$FIXED_PI_HOME/agent-dm" ;;
  *)
    echo "error: unknown profile '$profile' (expected 'work' or 'dm')" >&2
    return 1
    ;;
  esac
}

# resolve_or_die resolves $1 to an absolute, symlink-free path via
# `command -v`, or exits if it isn't on PATH.
resolve_or_die() {
  local name="$1" path
  if ! path="$(command -v "$name" 2>/dev/null)"; then
    echo "error: required tool not found on PATH: $name" >&2
    exit 1
  fi
  readlink -f "$path"
}

resolve_stack_bin() {
  local env_var="$1" name="$2" value="${!1:-}"
  if [ -n "$value" ]; then
    readlink -f "$value"
    return 0
  fi
  echo "warning: $env_var not set -- falling back to 'command -v $name' on this shell's PATH. Run via 'nix run .#<app>' for this to be set automatically." >&2
  resolve_or_die "$name"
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
helper_log_path() {
  local session_name="${1:?helper_log_path requires a SESSION_NAME}"
  mktemp "${TMPDIR:-/tmp}/pi-sandbox-helper-$session_name.XXXXXX"
}

# start_approval_helper INFO_FILE LOG_FILE: starts the approval helper in the
# background as a child of this process and sets the caller's HELPER_PID.
# Callers still poll INFO_FILE for the webhook URL; LOG_FILE only ever receives
# the helper's stderr.
start_approval_helper() {
  local info_file="${1:?start_approval_helper requires an INFO_FILE}"
  local log_file="${2:?start_approval_helper requires a LOG_FILE}"
  # fd 1 carries the startup JSON *and the bearer token*, so it is discarded
  # rather than logged; fd 2 is the helper's own diagnostics log.
  "$APPROVAL_HELPER_BIN" --ui auto --info-file "$info_file" --parent-pid "$$" \
    >/dev/null 2>>"$log_file" &
  HELPER_PID=$!
}

# validate_run_name rejects anything that could traverse out of $SESSIONS_ROOT
# ("..", "/", a leading "-").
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

nono_state_dir() {
  case "$(uname -s)" in
  Darwin) printf '%s\n' "${PI_STACK_NONO_STATE_ROOT:-/Users/Shared/pi-nono-state}" ;;
  *) printf '%s\n' "${PI_STACK_NONO_STATE_ROOT:-/var/lib/pi/nono-xdg-state}" ;;
  esac
}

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

nono_any_session_running() {
  local nono_bin="$1" state_dir="$2" output
  [ -d "$state_dir" ] || return 1
  output="$(sudo -u pi env XDG_STATE_HOME="$state_dir" "$nono_bin" ps 2>/dev/null)" || return 1
  [ -n "$output" ]
}

nono_list_live_sessions() {
  local nono_bin="$1" state_dir="$2"
  [ -d "$state_dir" ] || return 0
  sudo -u pi env XDG_STATE_HOME="$state_dir" "$nono_bin" ps 2>/dev/null |
    awk '{print $2}' | grep -E '^[A-Za-z0-9._-]+$' | grep -v "NAME" || true
}

# nono_list_live_main_sessions NONO_BIN STATE_DIR: live sessions minus any
# "<name>-shell" entries, for the no-name auto-select.
nono_list_live_main_sessions() {
  local nono_bin="$1" state_dir="$2"
  nono_list_live_sessions "$nono_bin" "$state_dir" | grep -v -- '-shell$' || true
}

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

nono_session_running() {
  local nono_bin="$1" state_dir="$2" session_name="$3"
  [ -d "$state_dir" ] || return 1
  sudo -u pi env XDG_STATE_HOME="$state_dir" "$nono_bin" ps 2>/dev/null | grep -q "$session_name"
}

# share_stat_uid PATH: prints PATH's owning uid, Linux (`stat -c`) or macOS
# (`stat -f`) flavoured.
share_stat_uid() {
  local path="$1"
  stat -c '%u' "$path" 2>/dev/null || stat -f '%u' "$path" 2>/dev/null
}

# The chmod the macOS share helpers apply ACLs with. Overridable so
# tests/share-cleanup.test.sh can record the operations instead of applying
# NFSv4 ACEs, which only macOS understands.
SHARE_CHMOD_BIN="${PI_STACK_CHMOD_BIN:-/bin/chmod}"

share_path_check() {
  local raw="${1:?share_path_check requires a PATH}"
  local resolved home_resolved owner_uid my_uid
  if [ ! -e "$raw" ]; then
    echo "error: path does not exist: $raw" >&2
    exit 1
  fi
  resolved="$(realpath "$raw")"
  if [ "$resolved" = "/" ]; then
    echo "error: refusing to share '/' -- pick a narrower path" >&2
    exit 1
  fi
  home_resolved="$(realpath "$HOME" 2>/dev/null || printf '%s' "$HOME")"
  if [ "$resolved" = "$home_resolved" ]; then
    echo "error: refusing to share your entire \$HOME ($HOME) -- pick a narrower path" >&2
    exit 1
  fi
  owner_uid="$(share_stat_uid "$resolved")"
  my_uid="$(id -u)"
  if [ -z "$owner_uid" ]; then
    echo "error: could not stat $resolved to check its owner" >&2
    exit 1
  fi
  if [ "$owner_uid" != "$my_uid" ]; then
    echo "error: refusing to share $resolved -- not owned by you (uid $my_uid)" >&2
    exit 1
  fi
  printf '%s\n' "$resolved"
}

share_ensure_parent_traverse() {
  local path="${1:?share_ensure_parent_traverse requires a PATH}"
  local my_uid parent owner_uid
  my_uid="$(id -u)"
  local -a needs_grant=()
  parent="$path"
  while true; do
    parent="$(dirname "$parent")"
    [ "$parent" = "/" ] && break
    if sudo -u pi test -x "$parent" 2>/dev/null; then
      continue
    fi
    owner_uid="$(share_stat_uid "$parent")"
    if [ -z "$owner_uid" ]; then
      echo "error: share_ensure_parent_traverse: could not stat $parent to check its owner" >&2
      return 1
    fi
    if [ "$owner_uid" != "$my_uid" ]; then
      echo "error: user pi cannot traverse $parent and you do not own it, so it cannot be granted; fix its permissions (e.g. chmod o+x or an ACL as its owner) or share a path elsewhere" >&2
      return 1
    fi
    needs_grant+=("$parent")
  done

  for parent in "${needs_grant[@]:-}"; do
    [ -n "$parent" ] || continue
    case "$(uname -s)" in
    Linux)
      setfacl -m "u:pi:x" "$parent"
      ;;
    Darwin)
      "$SHARE_CHMOD_BIN" -a "user:pi allow search" "$parent" 2>/dev/null || true
      "$SHARE_CHMOD_BIN" +a "user:pi allow search" "$parent"
      ;;
    *)
      echo "error: share_ensure_parent_traverse: unsupported OS: $(uname -s)" >&2
      return 1
      ;;
    esac
  done
}

# share_darwin_ace ACL_USER KIND: prints the macOS ACL entry (the `chmod` mode)
# granting ACL_USER one of three access shapes. KIND is `file`, `dir` (the
# directory's own ACE) or `dir-inherit` (the inherit-only ACE a directory
# carries so files created in it inherit the file ACE). `pi` gets execute on
# files, the invoking user does not -- access(2)-based tools like pre-commit's
# check-executables-have-shebangs would otherwise see every shared file as
# executable.
share_darwin_ace() {
  local acl_user="$1" kind="$2"
  local base="delete,readattr,writeattr,readextattr,writeextattr,readsecurity"
  local file_exec=""
  if [ "$acl_user" = "pi" ]; then
    file_exec=",execute"
  fi
  local file_perms="read,write,append${file_exec},$base"
  local dir_perms="list,search,add_file,add_subdirectory,delete_child,$base"
  case "$kind" in
  file) printf 'user:%s allow %s\n' "$acl_user" "$file_perms" ;;
  dir) printf 'user:%s allow %s,directory_inherit\n' "$acl_user" "$dir_perms" ;;
  dir-inherit) printf 'user:%s allow %s,file_inherit,only_inherit\n' "$acl_user" "$file_perms" ;;
  *)
    echo "error: share_darwin_ace: unknown kind: $kind" >&2
    return 1
    ;;
  esac
}

# share_darwin_chmod_batch OP ACE PATH...: applies one ACL operation to PATH...
# in a few batched chmod invocations instead of one process per path.
share_darwin_chmod_batch() {
  local op="$1" ace="$2"
  shift 2
  local batch_size=256 path
  local -a batch=()
  for path in "$@"; do
    batch+=("$path")
    if [ "${#batch[@]}" -ge "$batch_size" ]; then
      "$SHARE_CHMOD_BIN" "$op" "$ace" "${batch[@]}" || return 1
      batch=()
    fi
  done
  if [ "${#batch[@]}" -gt 0 ]; then
    "$SHARE_CHMOD_BIN" "$op" "$ace" "${batch[@]}" || return 1
  fi
}

# share_darwin_acl OP PATH ACL_USER...: applies (OP = +a / -a) the share ACEs
# for every ACL_USER to PATH, and -- when PATH is a directory -- to every
# directory and regular file beneath it. The tree is classified by ONE walk and
# the ACEs are then applied to all of it. Directories take two entries: one for
# the directory itself, and one inherit-only entry so newly created files
# inherit the file ACE. Symlinks and other non-regular entries are never
# touched, matching `find -type d`/`-type f`, which do not follow symlinks.
share_darwin_acl() {
  local op="$1" path="$2"
  shift 2
  local acl_user entry listing
  if [ $# -lt 1 ]; then
    echo "error: share_darwin_acl requires at least one ACL user" >&2
    return 1
  fi

  if [ ! -d "$path" ]; then
    for acl_user in "$@"; do
      share_darwin_chmod_batch "$op" "$(share_darwin_ace "$acl_user" file)" "$path" || return 1
    done
    return 0
  fi

  local -a dirs=() files=()
  listing="$(mktemp "${TMPDIR:-/tmp}/pi-share-acl.XXXXXX")" || return 1
  if ! find "$path" -print0 >"$listing"; then
    rm -f "$listing"
    return 1
  fi
  while IFS= read -r -d '' entry; do
    [ -n "$entry" ] || continue
    if [ -L "$entry" ]; then
      continue
    fi
    if [ -d "$entry" ]; then
      dirs+=("$entry")
    elif [ -f "$entry" ]; then
      files+=("$entry")
    fi
  done <"$listing"
  rm -f "$listing"

  for acl_user in "$@"; do
    if [ "${#dirs[@]}" -gt 0 ]; then
      share_darwin_chmod_batch "$op" "$(share_darwin_ace "$acl_user" dir)" "${dirs[@]}" || return 1
      share_darwin_chmod_batch "$op" "$(share_darwin_ace "$acl_user" dir-inherit)" "${dirs[@]}" || return 1
    fi
    if [ "${#files[@]}" -gt 0 ]; then
      share_darwin_chmod_batch "$op" "$(share_darwin_ace "$acl_user" file)" "${files[@]}" || return 1
    fi
  done
}

share_grant() {
  local path="${1:?share_grant requires a PATH}"
  local invoking_user
  invoking_user="$(id -un)"
  case "$(uname -s)" in
  Linux)
    setfacl -R -m "u:pi:rwX" "$path"
    if [ -d "$path" ]; then
      # `d:` entries only apply to directories -- setfacl errors on a plain
      # file, hence the -type d filter.
      find "$path" -type d -exec setfacl -m "d:u:pi:rwX" {} +
      find "$path" -type d -exec setfacl -m "d:u:${invoking_user}:rwX" {} +
    fi
    ;;
  Darwin)
    # `-a` before `+a` keeps this idempotent (best effort) instead of
    # accumulating duplicate ACEs on repeated launches. Both principals go
    # through one walk per op: their ACEs are independent, so the order across
    # principals cannot matter.
    share_darwin_acl -a "$path" pi "$invoking_user" 2>/dev/null || true
    share_darwin_acl +a "$path" pi "$invoking_user"
    ;;
  *)
    echo "error: share_grant: unsupported OS: $(uname -s)" >&2
    exit 1
    ;;
  esac
  share_ensure_parent_traverse "$path"
}

# share_file_lists_path FILE PATH: true (0) if FILE (one realpath per line)
# contains PATH itself, a parent of PATH, or a child of PATH.
share_file_lists_path() {
  local file="$1" path="$2" line
  [ -f "$file" ] || return 1
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$path" in
    "$line" | "$line"/*) return 0 ;;
    esac
    case "$line" in
    "$path"/*) return 0 ;;
    esac
  done <"$file"
  return 1
}

# share_release_blocked PATH SELF_RUN TREAT_SELF_MAIN_LIVE: true (0) if some
# OTHER run has a live main or shell session that lists PATH (or a
# parent/child of it), OR (TREAT_SELF_MAIN_LIVE=1) SELF_RUN's own main session
# is live and lists it.
share_release_blocked() {
  local path="$1" self_run="$2" treat_self_main_live="$3"
  local nono_bin run_dir run_name state_dir shared_file is_live
  nono_bin="$(resolve_stack_bin PI_STACK_NONO_BIN nono)"
  # Every session shares ONE nono XDG_STATE_HOME; computed once here.
  state_dir="$(nono_state_dir)"
  for run_dir in "$SESSIONS_ROOT"/*/; do
    [ -d "$run_dir" ] || continue
    run_name="$(basename "$run_dir")"
    shared_file="${run_dir%/}/shared-paths"
    sudo -u pi test -f "$shared_file" || continue
    # Process substitution, not a temp file: `pi` owns $shared_file, so reading
    # it still runs as `pi`.
    if ! share_file_lists_path <(sudo -u pi cat "$shared_file" 2>/dev/null) "$path"; then
      continue
    fi
    if [ "$run_name" = "$self_run" ]; then
      is_live=0
      [ "$treat_self_main_live" = "1" ] && nono_session_running "$nono_bin" "$state_dir" "$run_name" && is_live=1
      [ "$is_live" = "1" ] && return 0
      continue
    fi
    if nono_session_running "$nono_bin" "$state_dir" "$run_name" || nono_session_running "$nono_bin" "$state_dir" "${run_name}-shell"; then
      return 0
    fi
  done
  return 1
}

share_parent_still_needed() {
  local parent="$1" self_run="$2" treat_self_main_live="$3"
  local nono_bin run_dir run_name state_dir shared_file line is_live
  nono_bin="$(resolve_stack_bin PI_STACK_NONO_BIN nono)"
  # All sessions share ONE nono XDG_STATE_HOME.
  state_dir="$(nono_state_dir)"
  for run_dir in "$SESSIONS_ROOT"/*/; do
    [ -d "$run_dir" ] || continue
    run_name="$(basename "$run_dir")"
    shared_file="${run_dir%/}/shared-paths"
    sudo -u pi test -f "$shared_file" || continue
    is_live=0
    if [ "$run_name" = "$self_run" ]; then
      [ "$treat_self_main_live" = "1" ] && nono_session_running "$nono_bin" "$state_dir" "$run_name" && is_live=1
    else
      if nono_session_running "$nono_bin" "$state_dir" "$run_name" || nono_session_running "$nono_bin" "$state_dir" "${run_name}-shell"; then
        is_live=1
      fi
    fi
    [ "$is_live" = "1" ] || continue
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      case "$line" in
      "$parent"/*)
        return 0
        ;;
      esac
    done < <(sudo -u pi cat "$shared_file" 2>/dev/null)
  done
  return 1
}

share_release() {
  local path="${1:?share_release requires a PATH}"
  shift
  local self_run="" treat_self_main_live=0 noninteractive=0
  while [ $# -gt 0 ]; do
    case "$1" in
    --self-run)
      self_run="${2:?--self-run requires a NAME}"
      shift 2
      ;;
    --treat-self-main-live)
      treat_self_main_live=1
      shift
      ;;
    --noninteractive)
      noninteractive=1
      shift
      ;;
    *)
      echo "error: share_release: unknown argument: $1" >&2
      exit 1
      ;;
    esac
  done

  if share_release_blocked "$path" "$self_run" "$treat_self_main_live"; then
    echo "==> share_release: skipping $path -- still shared by another live run" >&2
    return 0
  fi

  local invoking_user invoking_group
  invoking_user="$(id -un)"
  invoking_group="$(id -gn)"

  local sudo_prefix=(sudo)
  [ "$noninteractive" = "1" ] && sudo_prefix=(sudo -n)

  if ! "${sudo_prefix[@]}" find "$path" -user pi -exec chown "${invoking_user}:${invoking_group}" {} +; then
    if [ "$noninteractive" = "1" ]; then
      echo "error: share_release: could not normalize ownership of $path without an interactive sudo prompt -- run 'nix run .#stop -- <name>' to finish restoring ownership/ACLs." >&2
    else
      echo "error: share_release: failed to normalize ownership of $path." >&2
    fi
    return 1
  fi

  case "$(uname -s)" in
  Linux)
    setfacl -R -x u:pi "$path" 2>/dev/null || true
    if [ -d "$path" ]; then
      find "$path" -type d -exec setfacl -x "d:u:pi" {} + 2>/dev/null || true
      find "$path" -type d -exec setfacl -x "d:u:${invoking_user}" {} + 2>/dev/null || true
    fi
    ;;
  Darwin)
    # Both principals in ONE walk: see share_darwin_acl.
    share_darwin_acl -a "$path" pi "$invoking_user" 2>/dev/null || true
    ;;
  esac

  local parent parent_owner_uid my_uid
  my_uid="$(id -u)"
  parent="$path"
  while true; do
    parent="$(dirname "$parent")"
    [ "$parent" = "/" ] && break
    if share_parent_still_needed "$parent" "$self_run" "$treat_self_main_live"; then
      continue
    fi
    parent_owner_uid="$(share_stat_uid "$parent")"
    [ "$parent_owner_uid" = "$my_uid" ] || continue
    case "$(uname -s)" in
    Linux) setfacl -x u:pi "$parent" 2>/dev/null || true ;;
    Darwin) "$SHARE_CHMOD_BIN" -a "user:pi allow search" "$parent" 2>/dev/null || true ;;
    esac
  done
}

# profile_flag_write RUN_DIR FLAG: records FLAG in RUN_DIR/profile-flag (as
# `pi`). Callers pass an already-validated flag.
profile_flag_write() {
  local run_dir="$1" flag="$2"
  printf '%s\n' "$flag" | sudo -u pi tee "$run_dir/profile-flag" >/dev/null
}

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
share_read_paths() {
  local run_dir="$1"
  sudo -u pi cat "$run_dir/shared-paths" 2>/dev/null || true
}

# share_write_workdir_path RUN_DIR PATH: records RUN_DIR's live-shared workdir
# path (as `pi`, same as shared-paths).
share_write_workdir_path() {
  local run_dir="$1" path="$2"
  printf '%s\n' "$path" | sudo -u pi tee "$run_dir/workdir-path" >/dev/null
}

# share_read_workdir_path RUN_DIR: prints RUN_DIR's recorded workdir path
# (empty if none -- callers must treat that as an error, not a default).
share_read_workdir_path() {
  local run_dir="$1"
  sudo -u pi cat "$run_dir/workdir-path" 2>/dev/null || true
}

# GIT_SAFE_DIR_ENV_VARS: every GIT_CONFIG_* name the helpers below export, so
# callers can fold them into a `sudo --preserve-env=...` list.
GIT_SAFE_DIR_ENV_VARS=()

# _git_env_var_track VAR: appends VAR to GIT_SAFE_DIR_ENV_VARS unless already
# listed.
_git_env_var_track() {
  local var="$1" seen
  for seen in "${GIT_SAFE_DIR_ENV_VARS[@]:-}"; do
    [ "$seen" = "$var" ] && return 0
  done
  GIT_SAFE_DIR_ENV_VARS+=("$var")
}

# _git_config_env_pair KEY VALUE: exports one GIT_CONFIG_KEY_i/GIT_CONFIG_VALUE_i
# pair, i being the current GIT_CONFIG_COUNT, bumps the count and tracks every
# exported name.
_git_config_env_pair() {
  local key="$1" value="$2" idx="${GIT_CONFIG_COUNT:-0}"
  export "GIT_CONFIG_KEY_${idx}=$key"
  export "GIT_CONFIG_VALUE_${idx}=$value"
  export GIT_CONFIG_COUNT=$((idx + 1))
  _git_env_var_track "GIT_CONFIG_KEY_${idx}"
  _git_env_var_track "GIT_CONFIG_VALUE_${idx}"
  _git_env_var_track GIT_CONFIG_COUNT
}

git_safe_dir_env() {
  local path
  GIT_SAFE_DIR_ENV_VARS=()
  for path in "$@"; do
    [ -n "$path" ] || continue
    _git_config_env_pair safe.directory "$path"
  done
}

git_author_identity_env() {
  local repo="${1:?git_author_identity_env requires a REPO_PATH}"
  local mode="${2:-}" name email
  case "$mode" in
  "" | --optional) ;;
  *)
    echo "error: git_author_identity_env: unknown argument: $mode" >&2
    exit 1
    ;;
  esac
  name="$(git -C "$repo" config --get user.name 2>/dev/null || true)"
  email="$(git -C "$repo" config --get user.email 2>/dev/null || true)"
  if [ -z "$name" ] || [ -z "$email" ]; then
    if [ "$mode" = "--optional" ]; then
      echo "warning: no git author identity could be resolved from $repo (user.name='$name', user.email='$email') -- continuing without forwarding one; a $(git commit) inside this session would fail with 'Author identity unknown' until $repo has a user.name/user.email configured." >&2
      return 0
    fi
    echo "error: cannot resolve a git author identity from $repo (user.name='$name', user.email='$email')." >&2
    echo "       The sandboxed 'pi' user runs with its own \$HOME, so your global git config is not visible inside the sandbox -- set the identity this repository should use, e.g.:" >&2
    echo "         git -C '$repo' config user.name 'Your Name'" >&2
    echo "         git -C '$repo' config user.email 'you@example.com'" >&2
    echo "       (or set both in your own ~/.gitconfig), then run this again." >&2
    exit 1
  fi
  _git_config_env_pair user.name "$name"
  _git_config_env_pair user.email "$email"
}

# --- helm chart-repository seeding (HELM_*) ----------------------------
#
# helm will not build a chart's dependencies unless every http(s):// repository
# URL its Chart.lock names has an entry in helm's repositories.yaml, which a
# fresh sandbox has none of. Rather than a remembered `helm repo add` per chart,
# the helpers below derive the definitions from the repository's own Chart.lock
# files, once per session, at launch.

# helm_repository_slug URL: the helm repo NAME used for URL. helm resolves a
# Chart.lock dependency by URL, never by repo name, so the name only has to be
# a stable, unique label: every run of non-alphanumeric characters collapsed
# into one "-".
helm_repository_slug() {
  local url="${1:?helm_repository_slug requires a URL}"
  local slug="${url#*://}"
  slug="${slug%%\?*}"
  slug="${slug%%#*}"
  slug="$(printf '%s\n' "$slug" | tr -c 'A-Za-z0-9' '-' | tr -s '-')"
  slug="${slug#-}"
  slug="${slug%-}"
  printf '%s\n' "$slug"
}

# helm_repositories_yaml CHARTS_DIR: a complete helm repositories.yaml
# covering every http(s):// chart repository named by a Chart.lock under
# CHARTS_DIR. Deduped by URL with trailing slashes normalized, in first-seen
# order over a path-sorted scan, with a fixed `generated` timestamp so repeated
# runs are byte-identical.
#
# `file://` and `oci://` dependencies are skipped: helm resolves both directly
# and neither is looked up in repositories.yaml. A missing CHARTS_DIR prints an
# empty document rather than failing the launch.
helm_repositories_yaml() {
  local charts_dir="${1:?helm_repositories_yaml requires a CHARTS_DIR}"
  local -a urls=()
  local seen=" " lock_file lock_url url key
  printf 'apiVersion: ""\n'
  printf 'generated: "1970-01-01T00:00:00Z"\n'
  if [ -d "$charts_dir" ]; then
    while IFS= read -r lock_file; do
      [ -n "$lock_file" ] || continue
      while IFS= read -r lock_url; do
        [ -n "$lock_url" ] || continue
        lock_url="${lock_url#\"}"
        lock_url="${lock_url%\"}"
        case "$lock_url" in
        http://* | https://*) ;;
        *) continue ;;
        esac
        key="$lock_url"
        while [ "${key%/}" != "$key" ]; do
          key="${key%/}"
        done
        case "$seen" in
        *" $key "*) continue ;;
        esac
        seen="$seen$key "
        urls+=("$lock_url")
      done < <(awk '/^[[:space:]]*repository:/ { print $2 }' "$lock_file")
    done < <(find "$charts_dir" -type f -name Chart.lock | sort)
  fi
  if [ "${#urls[@]}" -eq 0 ]; then
    printf 'repositories: []\n'
    return 0
  fi
  printf 'repositories:\n'
  for url in "${urls[@]}"; do
    printf -- '- name: %s\n  url: %s\n' "$(helm_repository_slug "$url")" "$url"
  done
}

# helm_seed_repositories CHARTS_DIR: create helm's pi-owned config/cache/data
# dirs and, if $HELM_REPOSITORY_CONFIG does not exist yet, seed it from
# helm_repositories_yaml CHARTS_DIR. Idempotent and non-destructive: an existing
# repositories.yaml -- including one the agent extended with `helm repo add` --
# is left exactly as it is.
helm_seed_repositories() {
  local charts_dir="${1:?helm_seed_repositories requires a CHARTS_DIR}"
  sudo -u pi mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME"
  if sudo -u pi test -e "$HELM_REPOSITORY_CONFIG"; then
    return 0
  fi
  helm_repositories_yaml "$charts_dir" | sudo -u pi tee "$HELM_REPOSITORY_CONFIG" >/dev/null
  echo "==> seeded $HELM_REPOSITORY_CONFIG from $charts_dir (helm repo definitions for this repository's charts)." >&2
}
