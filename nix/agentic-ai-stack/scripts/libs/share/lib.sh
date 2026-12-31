#include session

# Live file sharing: the ACL mechanism that shares the invoking user's workdir
# and every --add/--clone extra LIVE, read-write, at its real host path (see
# IMPLEMENTERS.md's "Live-share ACLs").

# share_stat_uid PATH: prints PATH's owning uid, Linux (`stat -c`) or macOS
# (`stat -f`) flavoured.
# shellcheck disable=SC2329
share_stat_uid() {
  local path="$1"
  stat -c '%u' "$path" 2>/dev/null || stat -f '%u' "$path" 2>/dev/null
}

# The chmod the macOS share helpers apply ACLs with. Overridable so
# tests/share-cleanup.test.sh can record the operations instead of applying
# NFSv4 ACEs, which only macOS understands.
SHARE_CHMOD_BIN="${PI_STACK_CHMOD_BIN:-/bin/chmod}"

# share_path_check PATH: resolves PATH and refuses outright anything the ACL
# model cannot safely handle -- "/", the invoking user's entire $HOME, a
# non-existent path, or a path they do not own.
# shellcheck disable=SC2329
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

# shellcheck disable=SC2329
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
# shellcheck disable=SC2329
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
# shellcheck disable=SC2329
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
# shellcheck disable=SC2329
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

# share_grant PATH: grants `pi` (and re-asserts the invoking user's own) access
# to PATH live, and a bare traverse grant on every parent directory up to
# (excluding) "/".
# shellcheck disable=SC2329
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
# shellcheck disable=SC2329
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
# shellcheck disable=SC2329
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

# shellcheck disable=SC2329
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

# share_release PATH [--self-run NAME] [--treat-self-main-live] [--noninteractive]:
# undoes share_grant -- `pi`-left-behind ownership normalized back to the
# invoking user, ACL entries removed, parent traverse grants dropped where
# nothing else needs them. Leaves PATH alone while another live session (or,
# with --treat-self-main-live, SELF_RUN's own main session) still lists it.
# shellcheck disable=SC2329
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
