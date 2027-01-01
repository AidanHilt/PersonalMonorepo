#!/bin/bash
# State, platform and ownership helpers for the UTM utilities. Nothing here
# exits: callers decide what a failure means.
#include utm-macos-automation
#include printing-and-output

ST_TEMPLATE_NAME="${ST_TEMPLATE_NAME:-}"
ST_TEMPLATE_ID="${ST_TEMPLATE_ID:-}"
ST_TEMPLATE_PREPARED="${ST_TEMPLATE_PREPARED:-}"
ST_TEST_NAME="${ST_TEST_NAME:-}"
ST_TEST_ID="${ST_TEST_ID:-}"
UTM_VM_LIST="${UTM_VM_LIST:-}"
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
    print_error "UTM's Apple backend needs macOS $min_macos_major or newer; this host runs '$UTM_HOST_VERSION'"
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
utm_require_utm5_creation() {
  local feature="$1" major="${UTM_VERSION%%.*}"
  case "$major" in
  '' | *[!0-9]*)
    print_error "Could not read the installed UTM's version ('${UTM_VERSION:-unknown}'), so $feature cannot be attempted; $feature needs UTM 5 or newer"
    return 1
    ;;
  esac
  if [[ "$major" -lt 5 ]]; then
    print_error "$feature needs UTM 5 or newer, which adds the scripting commands that create and install a macOS guest from an IPSW; the installed UTM is $UTM_VERSION. Upgrade UTM and inspect its dictionary with 'sdef /Applications/UTM.app/Contents/Resources/UTM.sdef'"
    return 1
  fi
  return 0
}

#shellcheck disable=SC2329
utm_state_load() {
  local file="$1" key value
  [[ -f "$file" ]] || return 0
  while IFS='=' read -r key value; do
    case "$key" in
    template_name) ST_TEMPLATE_NAME="$value" ;;
    template_id) ST_TEMPLATE_ID="$value" ;;
    template_prepared) ST_TEMPLATE_PREPARED="$value" ;;
    test_name) ST_TEST_NAME="$value" ;;
    test_id) ST_TEST_ID="$value" ;;
    esac
  done <"$file"
  return 0
}

#shellcheck disable=SC2329
utm_state_save() {
  local dir="$1" file="$2" tmp
  mkdir -p "$dir"
  tmp="$(mktemp "$file.XXXXXX")"
  {
    if [[ -n "$ST_TEMPLATE_NAME" ]]; then
      printf 'template_name=%s\n' "$ST_TEMPLATE_NAME"
    fi
    if [[ -n "$ST_TEMPLATE_ID" ]]; then
      printf 'template_id=%s\n' "$ST_TEMPLATE_ID"
    fi
    if [[ -n "$ST_TEMPLATE_PREPARED" ]]; then
      printf 'template_prepared=%s\n' "$ST_TEMPLATE_PREPARED"
    fi
    if [[ -n "$ST_TEST_NAME" ]]; then
      printf 'test_name=%s\n' "$ST_TEST_NAME"
    fi
    if [[ -n "$ST_TEST_ID" ]]; then
      printf 'test_id=%s\n' "$ST_TEST_ID"
    fi
  } >"$tmp"
  chmod 0600 "$tmp"
  mv -f "$tmp" "$file"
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
  local id="$1" label="$2" seconds="$3" attempts="$4"
  local attempt=0 state installing="" progress="" saw_installing="false"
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
