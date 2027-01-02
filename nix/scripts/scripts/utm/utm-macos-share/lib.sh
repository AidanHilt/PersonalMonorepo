#!/bin/bash
# The per-run shared directory that carries the guest bootstrap and the guest's
# SSH host public key back to the host. Nothing here exits: callers decide what
# a failure means.
#include utm-macos-automation
#include utm-macos-test-support
#include printing-and-output

SHARE_DIR="${SHARE_DIR:-}"
SHARE_ROOT="${SHARE_ROOT:-}"
SHARE_AUTHORIZED_ROOT="${SHARE_AUTHORIZED_ROOT:-}"
SHARE_RUN_ID="${SHARE_RUN_ID:-}"
SHARE_GUEST_KEY_FILE="guest-host-key.out"
SHARE_GUEST_KEY_TMP="guest-host-key.tmp"
SHARE_MAX_KEY_BYTES="4096"
SHARE_MAX_KNOWN_HOSTS_BYTES="4096"

#shellcheck disable=SC2329
utm_share_path_is_safe() {
  local path="$1"
  [[ "$path" =~ ^/[A-Za-z0-9._/-]+$ ]]
}

#shellcheck disable=SC2329
utm_share_dir_mode_ok() {
  local dir="$1" listing mode
  listing="$(ls -ld -- "$dir" 2>/dev/null)" || return 1
  mode="${listing%%[[:space:]]*}"
  [[ "$mode" == "drwx------" ]]
}

#shellcheck disable=SC2329
utm_share_require() {
  local dir="$1" label="$2"
  if [[ -z "$dir" ]]; then
    print_error "No $label is recorded; nothing was changed"
    return 1
  fi
  if ! utm_share_path_is_safe "$dir"; then
    print_error "The $label '$dir' is not an absolute path of plain ASCII path characters; refusing to use it"
    return 1
  fi
  if [[ -L "$dir" ]]; then
    print_error "The $label '$dir' is a symbolic link; refusing to follow it"
    return 1
  fi
  if [[ ! -d "$dir" ]]; then
    print_error "The $label '$dir' is not a directory; refusing to use it"
    return 1
  fi
  if [[ ! -O "$dir" ]]; then
    print_error "The $label '$dir' is not owned by the invoking user; refusing to use it"
    return 1
  fi
  if ! utm_share_dir_mode_ok "$dir"; then
    print_error "The $label '$dir' is not private (mode 0700); refusing to share it"
    return 1
  fi
  return 0
}

#shellcheck disable=SC2329
utm_share_join_path() {
  local base="$1" comp
  local -a parts=()
  IFS='/' read -r -a parts <<<"$2"
  for comp in ${parts[@]+"${parts[@]}"}; do
    case "$comp" in
    '' | .) continue ;;
    ..)
      if [[ "$base" != "/" ]]; then
        base="${base%/*}"
        if [[ -z "$base" ]]; then
          base="/"
        fi
      fi
      ;;
    *) base="${base%/}/$comp" ;;
    esac
  done
  printf '%s' "$base"
}

# Prints the physical form of `$1`; fails when an existing ancestor cannot be entered.
#shellcheck disable=SC2329
utm_share_physical_path() {
  local path="$1" rest="" physical=""
  if [[ "$path" != /* ]]; then
    return 1
  fi
  while [[ ! -e "$path" && ! -L "$path" ]]; do
    if [[ "$path" == "/" ]]; then
      return 1
    fi
    rest="/${path##*/}$rest"
    path="${path%/*}"
    if [[ -z "$path" ]]; then
      path="/"
    fi
  done
  physical="$(cd -P -- "$path" >/dev/null 2>&1 && pwd -P)" || return 1
  utm_share_join_path "$physical" "$rest"
}

# 0 prints the physical form of `$1` when it is an absolute path of plain ASCII.
#shellcheck disable=SC2329
utm_share_canonical_path() {
  local path="$1" physical=""
  utm_share_path_is_safe "$path" || return 1
  physical="$(utm_share_physical_path "$path")" || return 1
  utm_share_path_is_safe "$physical" || return 1
  printf '%s' "$physical"
}

#shellcheck disable=SC2329
utm_share_repository_root() {
  local dir=""
  dir="$(utm_share_physical_path "$PWD")" || return 0
  while [[ "$dir" != "/" ]]; do
    if [[ -e "$dir/.git" ]]; then
      printf '%s' "$dir"
      return 0
    fi
    dir="${dir%/*}"
    if [[ -z "$dir" ]]; then
      dir="/"
    fi
  done
  return 0
}

# 0 when `root`, already physical, may host a per-run share.
#shellcheck disable=SC2329
utm_share_root_is_allowed() {
  local root="$1" home="" repo=""
  if [[ -n "${HOME:-}" ]]; then
    home="$(utm_share_physical_path "$HOME")" || home="${HOME%/}"
    home="${home%/}"
    if [[ -n "$home" ]]; then
      case "$root" in
      "$home" | "$home"/*)
        print_error "The shared-directory root '$root' is inside your home directory; the per-run share must never expose a home directory, this repository or private keys, so point it at a temporary directory"
        return 1
        ;;
      esac
    fi
  fi
  repo="$(utm_share_repository_root)"
  if [[ -n "$repo" ]]; then
    case "$root" in
    "$repo" | "$repo"/*)
      print_error "The shared-directory root '$root' is inside the repository this workflow was started from ('$repo'); the per-run share must never expose a home directory, this repository or private keys, so point it at a temporary directory"
      return 1
      ;;
    esac
  fi
  return 0
}

#shellcheck disable=SC2329
utm_share_create() {
  local root="$1" run_id="$2" physical=""
  if [[ -z "$root" ]]; then
    print_error "No shared-directory root was given; nothing was created"
    return 1
  fi
  if ! utm_share_path_is_safe "$root"; then
    print_error "The shared-directory root '$root' contains characters this workflow will not type into a guest or share; choose a path without spaces"
    return 1
  fi
  if ! physical="$(utm_share_canonical_path "$root")"; then
    print_error "The shared-directory root '$root' does not resolve to a directory of plain ASCII path characters, so no per-run share can be created there"
    return 1
  fi
  if ! utm_share_root_is_allowed "$physical"; then
    return 1
  fi
  mkdir -p -- "$physical" || {
    print_error "Could not create the shared-directory root '$physical'"
    return 1
  }
  if [[ -L "$physical" || ! -d "$physical" || ! -O "$physical" ]]; then
    print_error "The shared-directory root '$physical' is not a directory owned by the invoking user"
    return 1
  fi
  SHARE_ROOT="$physical"
  SHARE_DIR="$(mktemp -d "$physical/utm-macos-e2e.XXXXXX")" || {
    print_error "Could not create a private per-run shared directory under '$physical'"
    return 1
  }
  chmod 700 "$SHARE_DIR" || return 1
  if ! SHARE_DIR="$(utm_share_canonical_path "$SHARE_DIR")"; then
    print_error "The per-run shared directory created under '$physical' does not resolve to a directory of plain ASCII path characters; refusing to share it"
    return 1
  fi
  if ! utm_share_require "$SHARE_DIR" "per-run shared directory"; then
    return 1
  fi
  SHARE_RUN_ID="$run_id"
  printf 'run_id=%s\nclone=\n' "$run_id" >"$SHARE_DIR/run-marker" || return 1
  chmod 644 "$SHARE_DIR/run-marker" || return 1
  print_status "Created the per-run shared directory $SHARE_DIR"
  return 0
}

#shellcheck disable=SC2329
utm_share_bind_clone() {
  local clone_id="$1"
  printf 'run_id=%s\nclone=%s\n' "$SHARE_RUN_ID" "$clone_id" >"$SHARE_DIR/run-marker" || return 1
  chmod 644 "$SHARE_DIR/run-marker" || return 1
  return 0
}

#shellcheck disable=SC2329
utm_share_register() {
  local clone_id="$1" line entries=0 reported="" physical=""
  print_status "Registering $SHARE_DIR as the only shared directory of $(utm_describe_vm "$clone_id")"
  utm_automation set-share "$clone_id" "$SHARE_DIR" || return 1
  utm_automation query-share "$clone_id" || return 1
  while IFS= read -r line; do
    line="$(utm_trim "$line")"
    [[ -z "$line" ]] && continue
    entries=$((entries + 1))
    reported="$line"
  done <<<"$UTM_REPLY"
  if [[ "$entries" -ne 1 ]]; then
    print_error "UTM reports $entries shared director(ies) for $(utm_describe_vm "$clone_id") where this workflow registers exactly one; refusing to boot a guest whose share association cannot be verified"
    return 1
  fi
  if ! utm_share_require "$SHARE_DIR" "per-run shared directory"; then
    return 1
  fi
  reported="${reported%/}"
  if [[ ! -e "$reported" ]]; then
    print_error "UTM reports the shared directory '$reported', which does not exist; refusing to boot a guest whose share association cannot be verified"
    return 1
  fi
  if [[ -L "$reported" ]]; then
    print_error "UTM reports the shared directory '$reported' as a symbolic link; this workflow registers the per-run directory itself, so refusing to boot a guest whose share association cannot be verified"
    return 1
  fi
  if ! physical="$(utm_share_canonical_path "$reported")"; then
    print_error "UTM reports the shared directory as '$reported', which is not an absolute path of plain ASCII characters that resolves to an existing directory; refusing to boot a guest whose share association cannot be verified"
    return 1
  fi
  if [[ "$physical" != "$SHARE_DIR" ]]; then
    print_error "UTM reports the shared directory as '$physical', which is not the same physical directory as '$SHARE_DIR'; refusing to boot a guest whose share association cannot be verified"
    return 1
  fi
  print_status "Verified that $SHARE_DIR is the clone's only shared directory, by the physical path UTM reports"
  return 0
}

#shellcheck disable=SC2329
utm_share_guest_key_path() {
  printf '%s/%s' "$SHARE_DIR" "$SHARE_GUEST_KEY_FILE"
}

# 0 prints the guest bootstrap phase the guest publishes next to its logs, 1 no
# phase yet, 2 refused.
#shellcheck disable=SC2329
utm_share_read_bootstrap_phase() {
  local dir="$1"
  local file="$dir/bootstrap.phase" phase=""
  if [[ -L "$file" ]]; then
    print_error "The guest bootstrap phase file $file is a symbolic link; refusing to read it" >&2
    return 2
  fi
  if [[ ! -e "$file" ]]; then
    return 1
  fi
  if [[ ! -f "$file" || ! -O "$file" ]]; then
    print_error "The guest bootstrap phase file $file is not a regular file owned by the invoking user; refusing to read it" >&2
    return 2
  fi
  IFS= read -r phase <"$file" || true
  printf '%s\n' "$phase"
  return 0
}

# 0 prints the guest's ssh-ed25519 host key line, 1 nothing usable yet, 2 refused.
# Diagnostics go to stderr, so a caller may capture the key on stdout.
#shellcheck disable=SC2329
utm_share_read_guest_key() {
  local clone_id="$1" file="$2" size marker_run marker_clone key_line algo blob extra=""
  if [[ -L "$file" ]]; then
    print_error "The guest host-key file $file is a symbolic link; refusing to read it" >&2
    return 2
  fi
  if [[ ! -e "$file" ]]; then
    return 1
  fi
  if [[ ! -f "$file" || ! -O "$file" ]]; then
    print_error "The guest host-key file $file is not a regular file owned by the invoking user; refusing to read it" >&2
    return 2
  fi
  size="$(wc -c <"$file")" || return 2
  size="$(utm_trim "$size")"
  if ! [[ "$size" =~ ^[0-9]+$ ]] || [[ "$size" -gt "$SHARE_MAX_KEY_BYTES" ]]; then
    print_error "The guest host-key file $file is an implausible $size bytes; refusing to trust it" >&2
    return 2
  fi
  if [[ -e "$SHARE_DIR/$SHARE_GUEST_KEY_TMP" ]]; then
    print_status "The guest is still writing $SHARE_GUEST_KEY_TMP; waiting for its rename to complete" >&2
    return 1
  fi
  marker_run=""
  marker_clone=""
  key_line=""
  extra=""
  {
    IFS= read -r marker_run || true
    IFS= read -r marker_clone || true
    IFS= read -r key_line || true
    IFS= read -r extra || true
  } <"$file"
  if [[ "$marker_run" != "run_id=$SHARE_RUN_ID" || "$marker_clone" != "clone=$clone_id" ]]; then
    print_error "The guest host-key file $file carries the marker '$marker_run / $marker_clone', not this run of $(utm_describe_vm "$clone_id"); refusing a stale record" >&2
    return 2
  fi
  if [[ -n "$extra" ]]; then
    print_error "The guest host-key file $file carries more than the three expected lines; refusing to parse it" >&2
    return 2
  fi
  algo="${key_line%% *}"
  blob="${key_line#* }"
  blob="${blob%% *}"
  if [[ "$algo" != "ssh-ed25519" ]]; then
    print_error "The guest reported host key algorithm '$algo'; this workflow only accepts ssh-ed25519" >&2
    return 2
  fi
  if ! [[ "$blob" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || [[ "${#blob}" -lt 68 || "${#blob}" -gt 120 ]]; then
    print_error "The guest reported a malformed ssh-ed25519 host key body; refusing to trust it" >&2
    return 2
  fi
  printf 'ssh-ed25519 %s\n' "$blob"
  return 0
}

#shellcheck disable=SC2329
utm_share_write_known_hosts() {
  local dir="$1" address="$2" key_line="$3" file
  case "$address" in
  '' | *[!0-9.]*)
    print_error "The guest address '$address' is not a dotted IPv4 address; refusing to build a known_hosts entry from it"
    return 1
    ;;
  esac
  file="$dir/known_hosts"
  if [[ -L "$file" ]]; then
    print_error "$file is a symbolic link; refusing to write it"
    return 1
  fi
  printf '%s %s\n' "$address" "$key_line" >"$file" || return 1
  chmod 600 "$file" || return 1
  print_status "Wrote a per-run known_hosts entry for the exact guest endpoint $address"
  return 0
}

# 0 when `dir` sits directly under the authorized root, printing nothing and
# setting SHARE_AUTHORIZED_ROOT to that root's physical form.
#shellcheck disable=SC2329
utm_share_authorized_root() {
  local root="$1" dir="$2" want="" parent=""
  if [[ -z "$root" ]]; then
    print_error "Refusing to remove '$dir': no shared-directory root is configured, so no per-run directory can be shown to belong to this workflow"
    return 1
  fi
  if ! want="$(utm_share_canonical_path "$root")"; then
    print_error "Refusing to remove '$dir': the shared-directory root '$root' is not an existing directory of plain ASCII path characters, so containment cannot be shown"
    return 1
  fi
  if ! parent="$(utm_share_physical_path "$(dirname -- "$dir")")"; then
    print_error "Refusing to remove '$dir': its parent directory does not resolve to an existing directory, so containment cannot be shown"
    return 1
  fi
  if [[ "$parent" != "$want" ]]; then
    print_error "Refusing to remove '$dir': it is not directly under the workflow's shared-directory root '$want', and this workflow only ever removes the per-run directories it created there"
    return 1
  fi
  SHARE_AUTHORIZED_ROOT="$want"
  return 0
}

# 0 when the directory holds the two-line run marker this workflow writes.
#shellcheck disable=SC2329
utm_share_marker_ok() {
  local dir="$1"
  local file="$dir/run-marker" first="" second="" extra=""
  if [[ -L "$file" || ! -f "$file" || ! -O "$file" ]]; then
    print_error "Refusing to remove '$dir': it carries no regular run-marker owned by the invoking user, and every per-run directory this workflow creates has one"
    return 1
  fi
  {
    IFS= read -r first || true
    IFS= read -r second || true
    IFS= read -r extra || true
  } <"$file"
  if ! [[ "$first" =~ ^run_id=[A-Za-z0-9._-]{1,64}$ ]]; then
    print_error "Refusing to remove '$dir': its run-marker starts with '$first', not a run id this workflow writes"
    return 1
  fi
  if ! [[ "$second" =~ ^clone=[A-Za-z0-9._-]*$ ]]; then
    print_error "Refusing to remove '$dir': its run-marker records '$second' as its clone, which is not an id this workflow writes"
    return 1
  fi
  if [[ -n "$extra" ]]; then
    print_error "Refusing to remove '$dir': its run-marker carries more lines than this workflow writes"
    return 1
  fi
  return 0
}

# 0 when the directory holds the single-line known_hosts this workflow writes.
#shellcheck disable=SC2329
utm_share_known_hosts_ok() {
  local dir="$1"
  local file="$dir/known_hosts" size=""
  if [[ -L "$file" || ! -f "$file" || ! -O "$file" ]]; then
    print_error "Refusing to remove '$dir': it carries no regular known_hosts owned by the invoking user, and every per-run known_hosts directory this workflow creates has one"
    return 1
  fi
  size="$(wc -c <"$file")" || return 1
  size="$(utm_trim "$size")"
  if ! [[ "$size" =~ ^[0-9]+$ ]] || [[ "$size" -gt "$SHARE_MAX_KNOWN_HOSTS_BYTES" ]]; then
    print_error "Refusing to remove '$dir': its known_hosts is an implausible $size bytes"
    return 1
  fi
  if ! grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3} ssh-ed25519 [A-Za-z0-9+/]+={0,2}$' -- "$file"; then
    print_error "Refusing to remove '$dir': its known_hosts is not the single pinned endpoint this workflow writes"
    return 1
  fi
  return 0
}

# 0 removed, 1 refused or failed. Only the per-run directories this workflow
# creates under `root` are ever removed, and the directory is renamed into a
# private name first so a replacement between the checks and the delete cannot
# be picked up instead.
#shellcheck disable=SC2329
utm_share_cleanup() {
  local root="$1" dir="$2" name="" trash=""
  if [[ -z "$dir" ]]; then
    print_error "No shared directory was given; nothing was removed"
    return 1
  fi
  if ! utm_share_path_is_safe "$dir"; then
    print_error "Refusing to remove '$dir': it is not an absolute path of plain ASCII path characters"
    return 1
  fi
  if [[ -L "$dir" ]]; then
    print_error "Refusing to remove '$dir': it is a symbolic link"
    return 1
  fi
  if [[ ! -e "$dir" ]]; then
    print_status "The per-run directory $dir is already gone; nothing to remove"
    return 0
  fi
  if [[ ! -d "$dir" || ! -O "$dir" ]]; then
    print_error "Refusing to remove '$dir': it is not a directory owned by the invoking user"
    return 1
  fi
  if ! utm_share_dir_mode_ok "$dir"; then
    print_error "Refusing to remove '$dir': it is not private (mode 0700), so it is not a per-run directory this workflow created"
    return 1
  fi
  if ! utm_share_authorized_root "$root" "$dir"; then
    return 1
  fi
  name="$(basename -- "$dir")"
  case "$name" in
  utm-macos-e2e.??????)
    utm_share_marker_ok "$dir" || return 1
    ;;
  ssh.??????)
    utm_share_known_hosts_ok "$dir" || return 1
    ;;
  *)
    print_error "Refusing to remove '$dir': the name '$name' is not one this workflow creates (utm-macos-e2e.XXXXXX or ssh.XXXXXX)"
    return 1
    ;;
  esac
  trash="$SHARE_AUTHORIZED_ROOT/.removing.$$"
  if [[ -e "$trash" || -L "$trash" ]]; then
    print_error "Refusing to remove '$dir': a leftover '$trash' is in the way, so remove that by hand and run this again"
    return 1
  fi
  if ! mv -- "$dir" "$trash"; then
    print_error "Refusing to remove '$dir': it could not be claimed for removal, so nothing was removed"
    return 1
  fi
  if ! rm -rf -- "$trash"; then
    print_error "The per-run directory is now '$trash' and could not be removed; remove it by hand"
    return 1
  fi
  print_status "Removed the per-run directory $dir"
  return 0
}
