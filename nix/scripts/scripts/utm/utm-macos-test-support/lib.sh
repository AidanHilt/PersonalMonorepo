#!/bin/bash
# State, platform and ownership helpers for the UTM utilities. Nothing here
# exits: callers decide what a failure means.
#include utm-macos-automation
#include printing-and-output

STATE_VERSION="2"

ST_TEMPLATE_NAME="${ST_TEMPLATE_NAME:-}"
ST_TEMPLATE_ID="${ST_TEMPLATE_ID:-}"
ST_TEMPLATE_BASELINE="${ST_TEMPLATE_BASELINE:-}"
ST_TEST_NAME="${ST_TEST_NAME:-}"
ST_TEST_ID="${ST_TEST_ID:-}"
ST_TEST_PROVISION="${ST_TEST_PROVISION:-}"
ST_STATE_LEGACY="${ST_STATE_LEGACY:-}"
UTM_VM_LIST="${UTM_VM_LIST:-}"
UTM_CLONE_ID="${UTM_CLONE_ID:-}"
UTM_VERSION="${UTM_VERSION:-}"
UTM_REPLY="${UTM_REPLY:-}"
UTM_HOST_ARCH="${UTM_HOST_ARCH:-}"
UTM_HOST_CPUS="${UTM_HOST_CPUS:-}"
UTM_HOST_PRODUCT="${UTM_HOST_PRODUCT:-}"
UTM_HOST_VERSION="${UTM_HOST_VERSION:-}"
HOST_CPUS="${HOST_CPUS:-}"
STATE_FILE="${STATE_FILE:-}"

#shellcheck disable=SC2329
utm_trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

#shellcheck disable=SC2329
utm_require_positive_integer() {
  local value="$1" label="$2"
  case "$value" in
  '' | *[!0-9]*)
    print_error "$label must be a positive integer, got '$value'"
    return 2
    ;;
  esac
  if [[ "$value" -le 0 ]]; then
    print_error "$label must be a positive integer, got '$value'"
    return 2
  fi
  return 0
}

#shellcheck disable=SC2329
utm_require_platform() {
  local min_macos_major="$1" major
  if ! utm_host_facts; then
    print_error "This utility needs macOS on Apple Silicon with UTM installed and AppleScript automation allowed"
    return 1
  fi
  case "$UTM_HOST_ARCH" in
  arm64 | aarch64) ;;
  *)
    print_error "UTM's Apple backend needs Apple Silicon; this host reports '$UTM_HOST_ARCH'"
    return 1
    ;;
  esac
  if [[ "$UTM_HOST_PRODUCT" != "macOS" ]]; then
    print_error "This utility needs macOS; this host reports '$UTM_HOST_PRODUCT'"
    return 1
  fi
  case "$UTM_HOST_CPUS" in
  '' | *[!0-9]*)
    print_error "Could not read the host's physical CPU count ('$UTM_HOST_CPUS')"
    return 1
    ;;
  esac
  HOST_CPUS="$UTM_HOST_CPUS"
  major="${UTM_HOST_VERSION%%.*}"
  case "$major" in
  '' | *[!0-9]*)
    print_error "Could not read the host's macOS version ('$UTM_HOST_VERSION')"
    return 1
    ;;
  esac
  if [[ "$major" -lt "$min_macos_major" ]]; then
    print_error "This workflow needs macOS $min_macos_major or newer on the host; this host runs '$UTM_HOST_VERSION'"
    return 1
  fi
  if ! utm_automation utm-version; then
    print_error "UTM is not installed, not running, or does not support AppleScript automation; install UTM and allow automation when macOS asks"
    return 1
  fi
  UTM_VERSION="$(utm_trim "$UTM_REPLY")"
  print_status "Host: $UTM_HOST_PRODUCT $UTM_HOST_VERSION on $UTM_HOST_ARCH, UTM ${UTM_VERSION:-unknown}"
  return 0
}

#shellcheck disable=SC2329
utm_version_at_least() {
  local want_major="$1" want_minor="$2" want_patch="$3"
  local major minor patch
  local -a parts=()
  case "$UTM_VERSION" in
  '' | *[!0-9.]*)
    return 1
    ;;
  esac
  IFS='.' read -r -a parts <<<"${UTM_VERSION%%[!0-9.]*}"
  major="${parts[0]:-0}"
  minor="${parts[1]:-0}"
  patch="${parts[2]:-0}"
  if [[ "$major" -ne "$want_major" ]]; then
    if [[ "$major" -lt "$want_major" ]]; then
      return 1
    fi
    return 0
  fi
  if [[ "$minor" -ne "$want_minor" ]]; then
    if [[ "$minor" -lt "$want_minor" ]]; then
      return 1
    fi
    return 0
  fi
  if [[ "$patch" -lt "$want_patch" ]]; then
    return 1
  fi
  return 0
}

#shellcheck disable=SC2329
utm_require_utm_version() {
  local want_major="$1" want_minor="$2" want_patch="$3" feature="$4"
  if ! utm_version_at_least "$want_major" "$want_minor" "$want_patch"; then
    print_error "$feature needs UTM ${want_major}.${want_minor}.${want_patch} or newer; the installed UTM is '${UTM_VERSION:-unknown}'. Upgrade UTM and inspect its dictionary with 'sdef /Applications/UTM.app/Contents/Resources/UTM.sdef'"
    return 1
  fi
  return 0
}

#shellcheck disable=SC2329
utm_state_load() {
  local file="$1" key value saw_version="" raw=""
  ST_TEMPLATE_NAME=""
  ST_TEMPLATE_ID=""
  ST_TEMPLATE_BASELINE=""
  ST_TEST_NAME=""
  ST_TEST_ID=""
  ST_TEST_PROVISION=""
  ST_STATE_LEGACY=""
  [[ -f "$file" ]] || return 0
  raw="$(cat -- "$file")"
  if [[ -n "$raw" && "$raw" != *$'\n'* ]]; then
    raw="$raw"$'\n'
  fi
  while IFS='=' read -r key value; do
    case "$key" in
    state_version) saw_version="$value" ;;
    template_name) ST_TEMPLATE_NAME="$value" ;;
    template_id) ST_TEMPLATE_ID="$value" ;;
    template_baseline) ST_TEMPLATE_BASELINE="$value" ;;
    template_prepared) ST_STATE_LEGACY="template_prepared" ;;
    test_name) ST_TEST_NAME="$value" ;;
    test_id) ST_TEST_ID="$value" ;;
    test_provision) ST_TEST_PROVISION="$value" ;;
    '') ;;
    *) ST_STATE_LEGACY="${ST_STATE_LEGACY:-$key}" ;;
    esac
  done <<<"$raw"
  if [[ -n "$raw" ]]; then
    if [[ -z "$saw_version" && -z "$ST_STATE_LEGACY" ]]; then
      ST_STATE_LEGACY="no_state_version"
    elif [[ -n "$saw_version" && "$saw_version" != "$STATE_VERSION" ]]; then
      ST_STATE_LEGACY="state_version=$saw_version"
    fi
  fi
  return 0
}

#shellcheck disable=SC2329
utm_state_save() {
  local dir="$1" file="$2" tmp
  mkdir -p "$dir"
  tmp="$(mktemp "$file.XXXXXX")"
  {
    printf 'state_version=%s\n' "$STATE_VERSION"
    if [[ -n "$ST_TEMPLATE_NAME" ]]; then
      printf 'template_name=%s\n' "$ST_TEMPLATE_NAME"
    fi
    if [[ -n "$ST_TEMPLATE_ID" ]]; then
      printf 'template_id=%s\n' "$ST_TEMPLATE_ID"
    fi
    if [[ -n "$ST_TEMPLATE_BASELINE" ]]; then
      printf 'template_baseline=%s\n' "$ST_TEMPLATE_BASELINE"
    fi
    if [[ -n "$ST_TEST_NAME" ]]; then
      printf 'test_name=%s\n' "$ST_TEST_NAME"
    fi
    if [[ -n "$ST_TEST_ID" ]]; then
      printf 'test_id=%s\n' "$ST_TEST_ID"
    fi
    if [[ -n "$ST_TEST_PROVISION" ]]; then
      printf 'test_provision=%s\n' "$ST_TEST_PROVISION"
    fi
  } >"$tmp"
  chmod 0600 "$tmp"
  mv -f "$tmp" "$file"
}

#shellcheck disable=SC2329
utm_state_reject_legacy() {
  [[ -z "$ST_STATE_LEGACY" ]] && return 0
  print_error "${STATE_FILE:-the state file} records '$ST_STATE_LEGACY', which this version cannot read. The old workflow installed macOS from a hand-picked IPSW, booted the template by hand and flagged it prepared; that template is not a pristine baseline and is never reused. Delete ${STATE_FILE:-the state file} (and the VMs it names in UTM) and run 'create-template' again"
  return 1
}

#shellcheck disable=SC2329
utm_state_require_baseline() {
  if [[ -z "$ST_TEMPLATE_ID" ]]; then
    print_error "No template is recorded in ${STATE_FILE:-the state file}; run 'create-template' first"
    return 1
  fi
  if [[ "$ST_TEMPLATE_BASELINE" != "installed" ]]; then
    print_error "Template $ST_TEMPLATE_NAME ($ST_TEMPLATE_ID) is not recorded as an installed, never-booted baseline; nothing was changed"
    return 1
  fi
  return 0
}

#shellcheck disable=SC2329
utm_vm_list_load() {
  utm_automation list-vms || return 1
  UTM_VM_LIST="$UTM_REPLY"
  return 0
}

#shellcheck disable=SC2329
utm_vm_name_by_id() {
  local want="$1" id name
  while IFS=$'\t' read -r id name; do
    if [[ "$id" == "$want" ]]; then
      printf '%s' "$name"
      return 0
    fi
  done <<<"$UTM_VM_LIST"
  return 1
}

#shellcheck disable=SC2329
utm_vm_id_by_name() {
  local want="$1" id name found=""
  while IFS=$'\t' read -r id name; do
    if [[ "$name" == "$want" ]]; then
      if [[ -n "$found" ]]; then
        printf '%s' "$found"
        return 2
      fi
      found="$id"
    fi
  done <<<"$UTM_VM_LIST"
  if [[ -z "$found" ]]; then
    return 1
  fi
  printf '%s' "$found"
}

#shellcheck disable=SC2329
utm_vm_status() {
  utm_automation vm-status "$1" || return 1
  utm_trim "$UTM_REPLY"
}

#shellcheck disable=SC2329
utm_describe_vm() {
  local id="$1" name
  if name="$(utm_vm_name_by_id "$id")"; then
    printf '%s (%s)' "$name" "$id"
  else
    printf '%s' "$id"
  fi
}

#shellcheck disable=SC2329
utm_verify_managed_vm() {
  local id="$1" expected_name="$2" label="$3" actual_name
  if ! actual_name="$(utm_vm_name_by_id "$id")"; then
    print_error "The recorded $label $expected_name ($id) is gone from UTM; nothing was changed. Delete ${STATE_FILE:-the state file} if you removed it in UTM yourself"
    return 1
  fi
  if [[ "$actual_name" != "$expected_name" ]]; then
    print_error "The recorded $label $expected_name ($id) is now named '$actual_name' in UTM; ${STATE_FILE:-the state file} does not describe it any more, so nothing was changed"
    return 1
  fi
  return 0
}

#shellcheck disable=SC2329
utm_require_stopped() {
  local id="$1" label="$2" status
  status="$(utm_vm_status "$id")" || return 1
  case "$status" in
  stopped) return 0 ;;
  esac
  print_error "$label '$id' is not stopped (UTM reports '$status'); shut it down in UTM and try again"
  return 1
}

#shellcheck disable=SC2329
utm_vm_id_occurrences() {
  local want="$1" count=0 id name
  while IFS=$'\t' read -r id name; do
    if [[ "$id" == "$want" ]]; then
      count=$((count + 1))
    fi
  done <<<"$UTM_VM_LIST"
  printf '%s' "$count"
}

# UTM's duplicate returns no clone reference, so the clone is identified from
# the inventory: exactly one VM that the duplicate added, under the requested
# name, stopped, and sharing no id with the template or anything pre-existing.
#shellcheck disable=SC2329
utm_clone_template() {
  local source_id="$1" source_name="$2" target_name="$3"
  local id name known=" " existing="" rc=0 candidate="" matches=0 actual="" status=""
  UTM_CLONE_ID=""
  if [[ -z "$source_id" || -z "$source_name" || -z "$target_name" ]]; then
    print_error "Cloning needs a recorded template id and name plus a new VM name; nothing was changed"
    return 1
  fi
  if ! utm_vm_list_load; then
    print_error "UTM's virtual machine inventory could not be read, so '$target_name' was not cloned; nothing was changed"
    return 1
  fi
  utm_verify_managed_vm "$source_id" "$source_name" "template" || return 1
  utm_require_stopped "$source_id" "template" || return 1
  existing="$(utm_vm_id_by_name "$target_name")" || rc=$?
  case "$rc" in
  0)
    print_error "A UTM virtual machine named '$target_name' already exists ($existing) but is not recorded in ${STATE_FILE:-the state file}; refusing to touch it"
    return 1
    ;;
  2)
    print_error "More than one UTM virtual machine is named '$target_name'; refusing to guess which one to clone over"
    return 1
    ;;
  esac
  while IFS=$'\t' read -r id name; do
    if [[ -n "$id" ]]; then
      known="$known$id "
    fi
  done <<<"$UTM_VM_LIST"
  print_status "Cloning template $source_name ($source_id) to '$target_name'"
  if ! utm_automation duplicate "$source_id" "$target_name"; then
    print_error "UTM did not report the duplicate of template $source_name ($source_id) as successful, so whether '$target_name' was created is unknown. Inspect UTM before doing anything else: if it lists a VM named '$target_name', remove that VM in UTM yourself. Nothing was recorded, deleted or started, and the template $source_name ($source_id) is unchanged"
    return 1
  fi
  if ! utm_vm_list_load; then
    print_error "UTM accepted the duplicate of template $source_name ($source_id) but its inventory could not be read back, so whether '$target_name' was created is unknown. Inspect UTM before doing anything else: nothing was recorded, deleted or started, and the template $source_name ($source_id) is unchanged"
    return 1
  fi
  if ! actual="$(utm_vm_name_by_id "$source_id")"; then
    print_error "The template $source_name ($source_id) is no longer listed after the duplicate, so '$target_name' was not recorded. Inspect UTM before doing anything else; nothing was deleted or started"
    return 1
  fi
  if [[ "$actual" != "$source_name" ]]; then
    print_error "The template $source_id is now named '$actual' instead of '$source_name', so '$target_name' was not recorded. Inspect UTM before doing anything else; nothing was deleted or started"
    return 1
  fi
  while IFS=$'\t' read -r id name; do
    if [[ -z "$id" || "$name" != "$target_name" ]]; then
      continue
    fi
    case "$known" in
    *" $id "*) continue ;;
    esac
    matches=$((matches + 1))
    candidate="$id"
  done <<<"$UTM_VM_LIST"
  case "$matches" in
  0)
    print_error "UTM reported the duplicate of template $source_name ($source_id) as successful, but no new virtual machine named '$target_name' appeared in its inventory, so the outcome is unknown. Inspect UTM before doing anything else; nothing was recorded, deleted or started"
    return 1
    ;;
  1) ;;
  *)
    print_error "UTM lists $matches new virtual machines named '$target_name' after the duplicate; refusing to guess which one is the clone. Inspect UTM, remove the extras there, and delete ${STATE_FILE:-the state file} if the clone is one of them; nothing was recorded, deleted or started"
    return 1
    ;;
  esac
  if [[ "$candidate" == "$source_id" ]]; then
    print_error "UTM reported the new virtual machine '$target_name' under the template's own id ($source_id); refusing to treat the template as the clone. Nothing was recorded, deleted or started"
    return 1
  fi
  if [[ "$(utm_vm_id_occurrences "$candidate")" != "1" ]]; then
    print_error "UTM lists id $candidate more than once after the duplicate, so the new virtual machine '$target_name' cannot be identified; nothing was recorded, deleted or started"
    return 1
  fi
  if ! status="$(utm_vm_status "$candidate")"; then
    print_error "The status of the new virtual machine '$target_name' ($candidate) could not be read, so it was not recorded; inspect UTM before doing anything else, and nothing was deleted or started"
    return 1
  fi
  if [[ "$status" != "stopped" ]]; then
    print_error "The new virtual machine '$target_name' ($candidate) is '$status' rather than stopped, so it was not recorded as the clone; inspect it in UTM, and no virtual machine was deleted or started"
    return 1
  fi
  UTM_CLONE_ID="$candidate"
  return 0
}

#shellcheck disable=SC2329
utm_confirm() {
  local prompt="$1" response
  if ! read -rp "$prompt (y/N) " response; then
    print_error "No confirmation could be read; nothing was changed"
    return 1
  fi
  case "$response" in
  [yY] | [yY][eE][sS]) return 0 ;;
  esac
  print_warning "Refused; nothing was changed"
  return 1
}

#shellcheck disable=SC2329
utm_stop_and_verify() {
  local id="$1" label="$2" seconds="$3" attempts="$4" attempt=0 status
  if status="$(utm_vm_status "$id")" && [[ "$status" == "stopped" ]]; then
    return 0
  fi
  print_status "Stopping $label $(utm_describe_vm "$id")"
  utm_automation stop "$id" || return 1
  while [[ "$attempt" -lt "$attempts" ]]; do
    if status="$(utm_vm_status "$id")" && [[ "$status" == "stopped" ]]; then
      print_status "$label $(utm_describe_vm "$id") is stopped"
      return 0
    fi
    sleep "$seconds"
    attempt=$((attempt + 1))
  done
  print_error "$label $(utm_describe_vm "$id") did not stop (UTM still reports '${status:-unknown}'); refusing to delete it"
  return 1
}

#shellcheck disable=SC2329
utm_install_progress_complete() {
  case "$1" in
  1) return 0 ;;
  1.0*)
    if [[ "$1" =~ ^1\.0+$ ]]; then
      return 0
    fi
    ;;
  esac
  return 1
}

# 0 finished, 1 unreadable state, 2 stopped early, 3 still running.
#shellcheck disable=SC2329
utm_install_wait() {
  local id="$1" label="$2" seconds="$3" attempts="$4" quiet_after="$5"
  local attempt=0 state installing="" progress="" saw_installing="false"
  local last_progress="" reported_zero="false"
  while [[ "$attempt" -lt "$attempts" ]]; do
    if ! utm_automation install-state "$id"; then
      return 1
    fi
    state="$(utm_trim "$UTM_REPLY")"
    if [[ "$state" != *$'\t'* ]]; then
      print_error "UTM reported an unreadable install state ('$state') for $label $(utm_describe_vm "$id")"
      return 1
    fi
    installing="${state%%$'\t'*}"
    progress="${state#*$'\t'}"
    if [[ "$installing" == "true" ]]; then
      saw_installing="true"
      if [[ "$progress" != "$last_progress" ]]; then
        print_status "$label $(utm_describe_vm "$id") install progress: $progress"
        last_progress="$progress"
      elif [[ "$reported_zero" == "false" && "$attempt" -ge "$quiet_after" ]]; then
        reported_zero="true"
        print_status "UTM still reports install progress $progress; it may be downloading the latest compatible Apple image, and progress can sit at 0 until that download finishes"
      fi
      sleep "$seconds"
      attempt=$((attempt + 1))
      continue
    fi
    if utm_install_progress_complete "$progress"; then
      return 0
    fi
    if [[ "$saw_installing" == "true" ]]; then
      print_error "The macOS install in $label $(utm_describe_vm "$id") stopped at progress '$progress' without completing"
      return 2
    fi
    sleep "$seconds"
    attempt=$((attempt + 1))
  done
  print_error "The macOS install in $label $(utm_describe_vm "$id") was still not finished after $attempts checks (last state '${installing:-unknown} ${progress:-unknown}')"
  return 3
}
