# picrophone's socket directory (macOS only).
#
# Picrophone.app runs OUTSIDE the profile, in the invoking user's GUI session, and
# the socket `pi` binds here carries no authentication. The directory therefore
# stays pi-owned mode 0700 -- mode bits describe pi, not the invoking user, so a
# voice launch adds EXACTLY two macOS ACL entries for that user: search on the
# directory, and write inherited by (only) the children created in it, which is
# what the app's connect(2) needs on the socket itself.
#
# The extension binds <tmpdir>/picrophone/stt-<pid>-<time>.sock, so the directory
# has to exist pi-owned before nono starts; personas/shared/common.base.json
# grants bind on its DIRECT children (macOS only, every persona).
# shellcheck disable=SC2034 # read by the launcher that sources this library
PICROPHONE_SOCKET_DIR="/tmp/picrophone"

# Both ACL primitives go through `sudo -u pi` (the directory's owner) and use
# absolute /bin paths: only macOS's chmod speaks -a/+a/-a#, and only macOS's ls
# prints the "<index>: <principal> allow|deny <perms>" form parsed below.

# picrophone_socket_dir_acl_list DIR: DIR's ACL entries, one per line.
# shellcheck disable=SC2329
picrophone_socket_dir_acl_list() {
  sudo -u pi /bin/ls -lde "$1" | awk '/^[[:space:]]*[0-9]+:/'
}

# picrophone_socket_dir_acl OP SPEC DIR: one ACL operation on DIR.
# shellcheck disable=SC2329
picrophone_socket_dir_acl() {
  sudo -u pi /bin/chmod "$1" "$2" "$3"
}

# picrophone_socket_dir_acl_normalize PERMS: PERMS' permission tokens, sorted
# and comma-joined, so an entry's own token order never decides a match.
# shellcheck disable=SC2329
picrophone_socket_dir_acl_normalize() {
  local perms="${1:-}" token normalized=""
  while IFS= read -r token; do
    [ -n "$token" ] || continue
    normalized="${normalized:+$normalized,}$token"
  done < <(printf '%s\n' "$perms" | tr ',' '\n' | sort)
  printf '%s\n' "$normalized"
}

# picrophone_socket_dir_acl_specs: the two permission lists the app's side of
# the socket needs. `search` traverses the directory;
# `write,file_inherit,only_inherit` puts an inherited write ACE on every child
# `pi` creates (the only thing making the unauthenticated socket reachable)
# while only_inherit keeps that write off the directory itself.
# shellcheck disable=SC2329
picrophone_socket_dir_acl_specs() {
  printf '%s\n' "search"
  printf '%s\n' "write,file_inherit,only_inherit"
}

# picrophone_socket_dir_acl_desired: the specs above, normalized and sorted.
# shellcheck disable=SC2329
picrophone_socket_dir_acl_desired() {
  local spec
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    picrophone_socket_dir_acl_normalize "$spec"
  done < <(picrophone_socket_dir_acl_specs) | sort
}

# picrophone_socket_dir_acl_current DIR INVOKER: INVOKER's entries on DIR,
# normalized and sorted (a duplicated entry shows up twice, which is what makes
# a repeat run detectable as not-yet-idempotent).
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

# picrophone_socket_dir_acl_strip DIR INVOKER: deletes every ACL entry DIR
# carries for INVOKER, leaving other principals alone. Descending index order,
# because deleting an entry renumbers the ones after it.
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

# picrophone_socket_dir_acl_apply DIR: makes DIR carry exactly the entries
# picrophone_socket_dir_acl_specs lists for the invoking user. A repeat run is a
# no-op, so successive and concurrent sessions converge instead of accumulating
# duplicates.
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

# picrophone_socket_dir_acl_conflict DIR INVOKER: prints every allow entry that
# would give anyone other than 'pi' or INVOKER reach into DIR -- traversal, a
# write-ish grant, or inheritance into the children created there. Such an entry
# is refused rather than chmod'd: DIR has to stay a dedicated single-user
# directory for the grant above to mean what this launcher thinks it means.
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

# prepare_picrophone_socket_dir DIR [VOICE]: creates DIR (pi-owned, mode 0700)
# and, when VOICE=1, grants the invoking user the two ACL entries above. A VOICE
# launch returns non-zero on failure so the caller refuses to start voice input
# on a socket Picrophone.app could never reach; a non-voice launch warns and
# continues, and never touches DIR's ACLs at all.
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

  # Nothing below runs without the opt-in: a non-voice launch must leave the
  # ACLs exactly as another session left them.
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
