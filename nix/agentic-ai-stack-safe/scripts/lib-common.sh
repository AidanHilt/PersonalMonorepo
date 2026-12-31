#!/usr/bin/env bash
# lib-common.sh -- shared helpers for the session-wrapper scripts (ps.sh,
# attach.sh, stop.sh, shell.sh, start-agent.sh): resolve_or_die/
# resolve_stack_bin/validate_run_name/nono_state_dir/resolve_ca_bundle/
# agent_dir_for, plus the live-file-sharing primitives (share_path_check,
# share_grant, share_release and helpers,
# git_safe_dir_env/git_author_identity_env, the helm config/cache seeding
# helpers (helm_repositories_yaml/helm_seed_repositories), and the
# RUN_DIR/shared-paths + RUN_DIR/workdir-path + RUN_DIR/profile-flag
# bookkeeping helpers) used to share -- and later release -- the invoking
# user's workdir and every
# --add/--clone extra LIVE at its real host path via ACLs, instead of
# copying it into a pi-owned location. See each function's own comment
# below, and IMPLEMENTERS.md's "Live file sharing" section for the full
# model.
#
# Must be `source`d (not executed) by a caller that has already run
# `set -euo pipefail` and defines PERSONAL_MONOREPO_LOCATION (same
# convention as every script that sources this file).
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

# HELM_HOME_ROOT and the HELM_* locations below: helm's config, cache and
# data directories, plus the repositories.yaml the launcher seeds, for
# every sandboxed session. helm derives all of them from $HOME by default
# ($HOME/Library/Preferences/helm, $HOME/Library/Caches/helm and
# $HOME/Library/helm on macOS; $HOME/.config/helm and friends on Linux),
# so inside the sandbox they would land under the `pi` user's own home --
# and helm insists on being able to WRITE its config (repositories.yaml,
# repositories.lock) and its index cache, which is exactly why `helm
# dependency build` fails inside the sandbox. It also refuses to resolve
# an `http(s)://` dependency that has no matching entry in that
# repositories.yaml ("Error: no repository definition for https://..."),
# which a fresh session never has -- see helm_repositories_yaml below for
# how one is derived from this repository's own Chart.lock files.
#
# Pinned to one fixed, pi-owned scratch root under /tmp (already granted
# read-write by both base profiles) rather than anything derived from
# $HOME, and shared across sessions so the repo index cache is reused.
# profiles/work.base.json and profiles/dm.base.json carry the SAME four
# values in `environment.set_vars` (the `work-profile` flake check asserts
# they match these constants), which is how they reach helm: set_vars is
# injected into the payload AFTER nono's allow_vars filtering, so --
# unlike GOCACHE/GOPATH -- nothing here is exported, preserved, or
# allow-listed by the launcher. NOT overridable via env: flake-owned paths,
# like PI_USER_HOME/NIX_COMMAND_HOME.
HELM_HOME_ROOT="/tmp/pi-helm"
# shellcheck disable=SC2034 # used by the scripts that `source` this file
# (start-agent.sh, shell.sh) and by the helm_* helpers below, not by this
# file itself.
HELM_CONFIG_HOME="$HELM_HOME_ROOT/config"
HELM_CACHE_HOME="$HELM_HOME_ROOT/cache"
HELM_DATA_HOME="$HELM_HOME_ROOT/data"
HELM_REPOSITORY_CONFIG="$HELM_CONFIG_HOME/repositories.yaml"

# HELM_CHARTS_DIR: this repository's helm charts, scanned at launch for
# Chart.lock files so helm_seed_repositories below can derive the chart
# repository definitions those charts need (see that function's own
# comment). Monorepo-relative, but resolved from the same
# PERSONAL_MONOREPO_LOCATION as STACK_DIR above.
# shellcheck disable=SC2034 # used by the scripts that `source` this file
# (start-agent.sh, shell.sh), not by this file itself.
HELM_CHARTS_DIR="$PERSONAL_MONOREPO_LOCATION/kubernetes/helm-charts"

# FIXED_AGENT_DIR / FIXED_PI_HOME: the persistent, per-profile
# PI_CODING_AGENT_DIR trees -- replaces the old per-run
# <RUNS_ROOT>/<name>/pi/agent tree. There is one per PROFILE (see
# agent_dir_for below): FIXED_AGENT_DIR is the WORK profile's
# ($FIXED_PI_HOME/agent) and the DM profile gets its own sibling,
# $FIXED_PI_HOME/agent-dm. Every session of a given profile shares that
# profile's agent dir, whatever its --name, and NEITHER is ever deleted
# by any script in this stack (only ever added/overwritten -- see
# start-agent.sh's seeding step); that is what makes `pi --resume` keep
# working across launches now that sessions no longer each get their own
# state tree. Both live under FIXED_PI_HOME so the launcher's single
# --add "$FIXED_PI_HOME" grant covers either one, and so both profiles
# share the one web-search.json below. Mirrors pi's own default
# ($HOME/.pi/agent) under the `pi` user's actual home ($PI_USER_HOME,
# i.e. /var/lib/pi), on the theory that this is the path pi's own code
# (e.g. the web-search feature) most likely assumes a sibling
# web-search.json lives next to -- an inference, since pi's own source
# isn't vendored in this checkout. NOT overridable via env -- these are
# flake-owned, fixed locations, not a per-launch choice.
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

# resolve_or_die: resolves $1 to an absolute, symlink-free path via
# `command -v`, or exits with an error if it isn't found on PATH.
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

# validate_run_name: a run/session name must be a plain path-segment-safe
# token -- rejects anything that could traverse out of $SESSIONS_ROOT
# (e.g. "..", "/", or a leading "-" that a tool might misread as a flag).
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

# nono_list_live_main_sessions NONO_BIN STATE_DIR: nono_list_live_sessions,
# minus any "<name>-shell" entries (shell.sh's own session suffix) -- used
# by attach.sh/shell.sh/stop.sh's no-name auto-select (see
# resolve_name_or_auto below).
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

# share_stat_uid PATH: prints PATH's owning uid, Linux (`stat -c`) or
# macOS (`stat -f`) flavoured, whichever works.
share_stat_uid() {
  local path="$1"
  stat -c '%u' "$path" 2>/dev/null || stat -f '%u' "$path" 2>/dev/null
}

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
      /bin/chmod -a "user:pi allow search" "$parent" 2>/dev/null || true
      /bin/chmod +a "user:pi allow search" "$parent"
      ;;
    *)
      echo "error: share_ensure_parent_traverse: unsupported OS: $(uname -s)" >&2
      return 1
      ;;
    esac
  done
}

share_darwin_acl() {
  local op="$1" path="$2" acl_user="$3"
  local base="delete,readattr,writeattr,readextattr,writeextattr,readsecurity"
  local file_exec=""
  [ "$acl_user" = "pi" ] && file_exec=",execute"
  local file_perms="read,write,append${file_exec},$base"
  local dir_perms="list,search,add_file,add_subdirectory,delete_child,$base"
  if [ -d "$path" ]; then
    find "$path" -type d -exec /bin/chmod "$op" "user:$acl_user allow $dir_perms,directory_inherit" {} +
    find "$path" -type d -exec /bin/chmod "$op" "user:$acl_user allow $file_perms,file_inherit,only_inherit" {} +
    find "$path" -type f -exec /bin/chmod "$op" "user:$acl_user allow $file_perms" {} +
  else
    /bin/chmod "$op" "user:$acl_user allow $file_perms" "$path"
  fi
}

share_grant() {
  local path="${1:?share_grant requires a PATH}"
  local invoking_user
  invoking_user="$(id -un)"
  case "$(uname -s)" in
  Linux)
    setfacl -R -m "u:pi:rwX" "$path"
    if [ -d "$path" ]; then
      # `d:` (default) entries only apply to directories -- setfacl
      # errors if asked to set one on a plain file, hence the -type d
      # filter here rather than a single blanket -R call.
      find "$path" -type d -exec setfacl -m "d:u:pi:rwX" {} +
      find "$path" -type d -exec setfacl -m "d:u:${invoking_user}:rwX" {} +
    fi
    ;;
  Darwin)
    # `-a` before `+a` on each entry keeps this idempotent (best effort)
    # rather than accumulating duplicate ACEs on repeated launches.
    # See share_darwin_acl for why directories and files get different
    # entries.
    local acl_user
    for acl_user in pi "$invoking_user"; do
      share_darwin_acl -a "$path" "$acl_user" 2>/dev/null || true
      share_darwin_acl +a "$path" "$acl_user"
    done
    ;;
  *)
    echo "error: share_grant: unsupported OS: $(uname -s)" >&2
    exit 1
    ;;
  esac
  share_ensure_parent_traverse "$path"
}

# share_file_lists_path FILE PATH: true (0) if FILE (one realpath per
# line) contains PATH itself, a parent of PATH, or a child of PATH.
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

# share_release_blocked PATH SELF_RUN TREAT_SELF_MAIN_LIVE: true (0) if
# some OTHER run (not SELF_RUN) has a live session (its main "<run>" or
# its "<run>-shell") that lists PATH (or a parent/child of it) in its
# own shared-paths file, OR (when TREAT_SELF_MAIN_LIVE=1) SELF_RUN's own
# main "<name>" session is itself still live and lists it.
share_release_blocked() {
  local path="$1" self_run="$2" treat_self_main_live="$3"
  local nono_bin run_dir run_name state_dir shared_file is_live
  nono_bin="$(resolve_stack_bin PI_STACK_NONO_BIN nono)"
  # All sessions now share ONE nono XDG_STATE_HOME (see nono_state_dir) --
  # computed once here rather than per-iteration, unlike the old
  # per-run nono_state_dir_for(run_name).
  state_dir="$(nono_state_dir)"
  for run_dir in "$SESSIONS_ROOT"/*/; do
    [ -d "$run_dir" ] || continue
    run_name="$(basename "$run_dir")"
    shared_file="${run_dir%/}/shared-paths"
    sudo -u pi test -f "$shared_file" || continue
    # Process substitution (not a temp file) -- `pi` owns $shared_file,
    # so reading it still has to run as `pi`, but there's nothing left
    # here for shellcheck to flag about reading/writing the same file.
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
  # All sessions now share ONE nono XDG_STATE_HOME -- see
  # share_release_blocked's identical comment above.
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
    local acl_user
    for acl_user in pi "$invoking_user"; do
      share_darwin_acl -a "$path" "$acl_user" 2>/dev/null || true
    done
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
    Darwin) /bin/chmod -a "user:pi allow search" "$parent" 2>/dev/null || true ;;
    esac
  done
}

# profile_flag_write RUN_DIR FLAG: records FLAG in RUN_DIR/profile-flag
# (written as `pi`). Callers pass a flag they have already validated.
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
# Used by start-agent.sh (recording workdir + every --add/--clone extra)
# and shell.sh (recording whatever it granted on start, which today is
# just the already-recorded set it re-grants).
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
  # shellcheck disable=SC2024 # intentional, same idiom as write_as_pi
  # above: $tmp is already readable by the invoking user (no sudo
  # needed to open it for reading), only `tee`'s write to the pi-owned
  # destination runs as `pi`.
  sudo -u pi tee "$run_dir/shared-paths" <"$tmp" >/dev/null
  rm -f "$tmp"
}

# share_read_paths RUN_DIR: prints every path recorded in
# RUN_DIR/shared-paths, one per line (nothing at all if the file
# doesn't exist yet).
share_read_paths() {
  local run_dir="$1"
  sudo -u pi cat "$run_dir/shared-paths" 2>/dev/null || true
}

# share_write_workdir_path RUN_DIR PATH: records RUN_DIR's live-shared
# workdir path (written as `pi`, same as shared-paths).
share_write_workdir_path() {
  local run_dir="$1" path="$2"
  printf '%s\n' "$path" | sudo -u pi tee "$run_dir/workdir-path" >/dev/null
}

# share_read_workdir_path RUN_DIR: prints RUN_DIR's recorded workdir
# path (empty if none has been recorded -- callers must treat that as
# an error, not a default).
share_read_workdir_path() {
  local run_dir="$1"
  sudo -u pi cat "$run_dir/workdir-path" 2>/dev/null || true
}

# GIT_SAFE_DIR_ENV_VARS: every GIT_CONFIG_* variable name exported by the
# helpers below (deduped), so callers can fold them into a
# `sudo --preserve-env=...` list. Despite the name (kept for its original,
# safe.directory-only purpose), it now tracks the identity pairs too.
GIT_SAFE_DIR_ENV_VARS=()

# _git_env_var_track VAR: appends VAR to GIT_SAFE_DIR_ENV_VARS unless it's
# already listed -- more than one config pair tracks GIT_CONFIG_COUNT, and
# a preserve-env list gains nothing from repeating a name.
_git_env_var_track() {
  local var="$1" seen
  for seen in "${GIT_SAFE_DIR_ENV_VARS[@]:-}"; do
    [ "$seen" = "$var" ] && return 0
  done
  GIT_SAFE_DIR_ENV_VARS+=("$var")
}

# _git_config_env_pair KEY VALUE: exports one GIT_CONFIG_KEY_i=KEY /
# GIT_CONFIG_VALUE_i=VALUE pair, i being the CURRENT GIT_CONFIG_COUNT -- so
# successive calls (and any GIT_CONFIG_* state the caller already exported)
# append instead of clobbering each other -- bumps GIT_CONFIG_COUNT, and
# tracks every exported name via _git_env_var_track.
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
# helm will not build a chart's dependencies unless every http(s)://
# repository URL its Chart.lock names has a matching entry in helm's
# repositories.yaml, and a fresh sandbox has none (see the HELM_*
# constants' own comment above). Leaving that to a remembered `helm repo
# add` per chart is what broke agent-validate on every applications/ chart
# whose Chart.lock pulls the bjw-s library chart, so instead the two
# helpers below derive the needed repo definitions from the repository's
# OWN Chart.lock files, once per session, at launch: committing a chart
# with an http(s):// dependency is then all it takes for that chart to
# resolve in a fresh sandbox.

# helm_repository_slug URL: prints the helm repo NAME used for URL. helm
# resolves a Chart.lock dependency by URL (`urlutil.Equal`, which
# normalizes trailing slashes plus host/scheme case), never by repo name,
# so a name only has to be a stable, unique, CLI-friendly label. Derive it
# from the URL by collapsing every run of non-alphanumeric characters into
# one "-": https://bjw-s-labs.github.io/helm-charts/ becomes
# bjw-s-labs-github-io-helm-charts.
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

# helm_repositories_yaml CHARTS_DIR: prints a complete helm
# repositories.yaml document covering every http(s):// chart repository
# named by a Chart.lock anywhere under CHARTS_DIR. Deduped by URL with
# trailing slashes normalized (helm's own URL comparison does the same), in
# first-seen order over a path-sorted Chart.lock scan so the document is
# stable, and with a fixed `generated` timestamp so repeated runs are
# byte-identical.
#
# `file://` dependencies (this repository's own lib/ charts) and `oci://`
# ones (e.g. oci://registry-1.docker.io/cloudpirates) are skipped
# deliberately: helm resolves both directly, and neither has anything to
# look up in repositories.yaml. A CHARTS_DIR that doesn't exist (a session
# opened against a checkout with no charts) prints an empty document rather
# than failing the launch.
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

# helm_seed_repositories CHARTS_DIR: create helm's pi-owned config/cache/
# data directories and, if $HELM_REPOSITORY_CONFIG does not exist yet, seed
# it from helm_repositories_yaml CHARTS_DIR. Both steps are idempotent and
# neither is destructive: an existing repositories.yaml -- including one
# the agent itself extended with `helm repo add` -- is left exactly as it
# is, so a relaunch (or `--resume`) can never clobber it. Every write runs
# as the `pi` user, like every other write into pi-owned paths.
helm_seed_repositories() {
  local charts_dir="${1:?helm_seed_repositories requires a CHARTS_DIR}"
  sudo -u pi mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME"
  if sudo -u pi test -e "$HELM_REPOSITORY_CONFIG"; then
    return 0
  fi
  helm_repositories_yaml "$charts_dir" | sudo -u pi tee "$HELM_REPOSITORY_CONFIG" >/dev/null
  echo "==> seeded $HELM_REPOSITORY_CONFIG from $charts_dir (helm repo definitions for this repository's charts)." >&2
}
