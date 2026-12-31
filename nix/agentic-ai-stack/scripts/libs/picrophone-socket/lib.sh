# shellcheck disable=SC2034 # read by the launcher that sources this library
PICROPHONE_SOCKET_DIR="/tmp/picrophone"

# shellcheck disable=SC2329
picrophone_socket_dir_acl_list() {
  sudo -u pi /bin/ls -lde "$1" | awk '/^[[:space:]]*[0-9]+:/'
}

# shellcheck disable=SC2329
picrophone_socket_dir_acl() {
  sudo -u pi /bin/chmod "$1" "$2" "$3"
}

# shellcheck disable=SC2329
picrophone_socket_dir_acl_normalize() {
  local perms="${1:-}" token normalized=""
  while IFS= read -r token; do
    [ -n "$token" ] || continue
    normalized="${normalized:+$normalized,}$token"
  done < <(printf '%s\n' "$perms" | tr ',' '\n' | sort)
  printf '%s\n' "$normalized"
}

# shellcheck disable=SC2329
picrophone_socket_dir_acl_specs() {
  printf '%s\n' "search"
  printf '%s\n' "write,file_inherit,only_inherit"
}

# shellcheck disable=SC2329
picrophone_socket_dir_acl_desired() {
  local spec
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    picrophone_socket_dir_acl_normalize "$spec"
  done < <(picrophone_socket_dir_acl_specs) | sort
}

# shellcheck disable=SC2329
picrophone_socket_dir_acl_current() {
  local dir="$1" invoker="$2" entry principal perms
  while IFS= read -r entry; do
    principal="$(printf '%s\n' "$entry" | awk '{ print $2 }')"
    [ "$principal" = "user:$invoker" ] || continue
    case "$entry" in
    *" deny "*) continue ;;
    esac
    perms="$(printf '%s\n' "$entry" | awk '{ print $4 }')"
    picrophone_socket_dir_acl_normalize "$perms"
  done < <(picrophone_socket_dir_acl_list "$dir") | sort
}

# shellcheck disable=SC2329
picrophone_socket_dir_acl_strip() {
  local dir="$1" invoker="$2" index
  while IFS= read -r index; do
    [ -n "$index" ] || continue
    picrophone_socket_dir_acl -a# "$index" "$dir" || return 1
  done < <(picrophone_socket_dir_acl_list "$dir" |
    awk -v want="user:$invoker" '$2 == want { sub(/:$/, "", $1); print $1 }' |
    sort -rn)
}

# shellcheck disable=SC2329
picrophone_socket_dir_acl_apply() {
  local dir="$1" invoker current spec
  invoker="$(id -un)"
  current="$(picrophone_socket_dir_acl_current "$dir" "$invoker")"
  if [ "$current" = "$(picrophone_socket_dir_acl_desired)" ]; then
    return 0
  fi
  if [ -n "$current" ]; then
    picrophone_socket_dir_acl_strip "$dir" "$invoker" || return 1
  fi
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    picrophone_socket_dir_acl +a "user:$invoker allow $spec" "$dir" || return 1
  done < <(picrophone_socket_dir_acl_specs)
}

# shellcheck disable=SC2329
picrophone_socket_dir_acl_conflict() {
  local dir="$1" invoker="$2" entry principal perms token
  local -a tokens=()
  while IFS= read -r entry; do
    principal="$(printf '%s\n' "$entry" | awk '{ print $2 }')"
    case "$principal" in
    "user:$invoker" | user:pi | owner) continue ;;
    esac
    case "$entry" in
    *" deny "*) continue ;;
    esac
    perms="$(printf '%s\n' "$entry" | awk '{ print $4 }')"
    tokens=()
    IFS=, read -r -a tokens <<<"$perms"
    for token in "${tokens[@]:-}"; do
      case "$token" in
      list | search | execute | write | append | add_file | add_subdirectory | \
        delete | delete_child | writeattr | writeextattr | \
        file_inherit | directory_inherit | only_inherit | inherit_only)
        printf '%s\n' "$entry"
        break
        ;;
      esac
    done
  done < <(picrophone_socket_dir_acl_list "$dir")
}

# shellcheck disable=SC2329
prepare_picrophone_socket_dir() {
  local dir="$1" voice="${2:-0}" conflict
  local prefix="warning" consequence=""
  if [ "$voice" = "1" ]; then
    prefix="error"
    consequence=" --voice was requested, so this launch stops here rather than start voice input on a socket Picrophone.app cannot reach."
  fi

  if [ -L "$dir" ]; then
    echo "$prefix: $dir is a symlink -- voice input needs a real pi-owned directory there, and following a symlink would put the socket somewhere this launcher never verified.$consequence" >&2
    [ "$voice" = "1" ] && return 1
    return 0
  fi
  if ! sudo -u pi mkdir -p "$dir"; then
    echo "$prefix: could not create $dir as 'pi' -- voice input will not work this session.$consequence" >&2
    [ "$voice" = "1" ] && return 1
    return 0
  fi
  if ! sudo -u pi test -O "$dir"; then
    echo "$prefix: $dir exists but is not owned by 'pi' -- leaving it alone; voice input will not work until it is removed.$consequence" >&2
    [ "$voice" = "1" ] && return 1
    return 0
  fi
  sudo -u pi chmod 700 "$dir"

  [ "$voice" = "1" ] || return 0

  conflict="$(picrophone_socket_dir_acl_conflict "$dir" "$(id -un)")"
  if [ -n "$conflict" ]; then
    echo "error: $dir carries ACL entries that reach it or the sockets inside it for someone other than 'pi' and you, so this launcher will not change anything there:" >&2
    echo "         $conflict" >&2
    echo "         Remove them (e.g. '/bin/chmod -a# <index> $dir') or delete the directory, then relaunch.$consequence" >&2
    return 1
  fi
  if ! picrophone_socket_dir_acl_apply "$dir"; then
    echo "error: could not grant you access to the socket $dir will hold (macOS '/bin/chmod +a' failed).$consequence" >&2
    return 1
  fi
}
