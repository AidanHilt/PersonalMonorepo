#!/bin/bash

set -euo pipefail

#include printing-and-output
#include args-and-help
#include utm-macos-automation

readonly DEFAULT_TEMPLATE_NAME="utm-macos-template"
readonly DEFAULT_TEST_NAME="utm-macos-test"
readonly DEFAULT_MEMORY_MIB="8192"
readonly DEFAULT_DISK_MIB="65536"
readonly MINIMUM_MACOS_MAJOR="12"

# UTM_MACOS_TEST_OSASCRIPT and UTM_MACOS_TEST_STATE_DIR exist for this script's
# own test harness; neither is a supported runtime knob.
readonly UTM_OSASCRIPT="${UTM_MACOS_TEST_OSASCRIPT:-osascript}"
readonly STATE_DIR="${UTM_MACOS_TEST_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/utm-macos-test}"
readonly STATE_FILE="${STATE_DIR}/state"
readonly INSTALL_POLL_SECONDS="${UTM_MACOS_TEST_INSTALL_POLL_SECONDS:-5}"
readonly INSTALL_POLL_ATTEMPTS="${UTM_MACOS_TEST_INSTALL_POLL_ATTEMPTS:-1440}"
readonly STOP_POLL_SECONDS="${UTM_MACOS_TEST_STOP_POLL_SECONDS:-2}"
readonly STOP_POLL_ATTEMPTS="${UTM_MACOS_TEST_STOP_POLL_ATTEMPTS:-30}"

COMMAND=""
IPSW_PATH=""
TEMPLATE_NAME="$DEFAULT_TEMPLATE_NAME"
TEST_NAME="$DEFAULT_TEST_NAME"
MEMORY_MIB="$DEFAULT_MEMORY_MIB"
DISK_MIB="$DEFAULT_DISK_MIB"
CPU_CORES=""

HOST_CPUS=""
VM_LIST=""
ST_TEMPLATE_NAME=""
ST_TEMPLATE_ID=""
ST_TEMPLATE_PREPARED=""
ST_TEST_NAME=""
ST_TEST_ID=""

args_description "Manage the throwaway macOS test VM this repository's Darwin bootstrap test runs in. 'create-template' builds and installs a reusable template from an IPSW you already have on disk (no download); you then finish macOS Setup Assistant inside the VM, create a clean local user named test, shut the VM down, and run 'mark-prepared'. 'create-vm' clones that prepared template into the disposable test VM, and 'destroy'/'recreate' remove it. DESTRUCTIVE commands print their target and require interactive confirmation, and only ever touch VMs this state file records by id. Never downloads an IPSW, never installs Nix or Homebrew in the guest, and never stores a password."
args_example "$(basename "$0") create-template --ipsw-path \"\$HOME/Downloads/UniversalMac.ipsw\""
args_example "$(basename "$0") mark-prepared"
args_example "$(basename "$0") create-vm"
args_example "$(basename "$0") recreate"
args_positional "COMMAND" COMMAND "One of: create-template, mark-prepared, create-vm, destroy, recreate" required

args_value "" "--ipsw-path" IPSW_PATH "PATH" "macOS IPSW to install the template from (create-template)"
args_value "" "--template-name" TEMPLATE_NAME "NAME" "Template VM name (default $DEFAULT_TEMPLATE_NAME)"
args_value "" "--vm-name" TEST_NAME "NAME" "Test VM name (default $DEFAULT_TEST_NAME)"
args_value "" "--memory-mib" MEMORY_MIB "MIB" "Template memory in MiB (default $DEFAULT_MEMORY_MIB)"
args_value "" "--disk-mib" DISK_MIB "MIB" "Template disk size in MiB (default $DEFAULT_DISK_MIB)"
args_value "" "--cpu-cores" CPU_CORES "COUNT" "Template CPU cores (default: half the host's physical cores, at least 1)"

args_parse "$@" || {
  rc=$?
  exit "$(args_rc "$rc")"
}

trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

fail() {
  print_error "$1"
  exit 1
}

require_positive_integer() {
  local value="$1" label="$2"
  case "$value" in
  '' | *[!0-9]*)
    print_error "$label must be a positive integer, got '$value'"
    exit 2
    ;;
  esac
  if [[ "$value" -le 0 ]]; then
    print_error "$label must be a positive integer, got '$value'"
    exit 2
  fi
}

require_platform() {
  if ! utm_host_facts; then
    print_error "This utility needs macOS on Apple Silicon with UTM installed and AppleScript automation allowed"
    exit 1
  fi
  case "$UTM_HOST_ARCH" in
  arm64 | aarch64) ;;
  *)
    print_error "UTM's Apple backend needs Apple Silicon; this host reports '$UTM_HOST_ARCH'"
    exit 1
    ;;
  esac
  if [[ "$UTM_HOST_PRODUCT" != "macOS" ]]; then
    print_error "This utility needs macOS; this host reports '$UTM_HOST_PRODUCT'"
    exit 1
  fi
  case "$UTM_HOST_CPUS" in
  '' | *[!0-9]*)
    print_error "Could not read the host's physical CPU count ('$UTM_HOST_CPUS')"
    exit 1
    ;;
  esac
  HOST_CPUS="$UTM_HOST_CPUS"
  local major="${UTM_HOST_VERSION%%.*}"
  case "$major" in
  '' | *[!0-9]*)
    print_error "Could not read the host's macOS version ('$UTM_HOST_VERSION')"
    exit 1
    ;;
  esac
  if [[ "$major" -lt "$MINIMUM_MACOS_MAJOR" ]]; then
    print_error "UTM's Apple backend needs macOS $MINIMUM_MACOS_MAJOR or newer; this host runs '$UTM_HOST_VERSION'"
    exit 1
  fi
  if ! utm_automation utm-version; then
    print_error "UTM is not installed, not running, or does not support AppleScript automation; install UTM 4 or newer and allow automation when macOS asks"
    exit 1
  fi
  print_status "Host: $UTM_HOST_PRODUCT $UTM_HOST_VERSION on $UTM_HOST_ARCH, UTM $UTM_REPLY"
}

load_state() {
  [[ -f "$STATE_FILE" ]] || return 0
  local key value
  while IFS='=' read -r key value; do
    case "$key" in
    template_name) ST_TEMPLATE_NAME="$value" ;;
    template_id) ST_TEMPLATE_ID="$value" ;;
    template_prepared) ST_TEMPLATE_PREPARED="$value" ;;
    test_name) ST_TEST_NAME="$value" ;;
    test_id) ST_TEST_ID="$value" ;;
    esac
  done <"$STATE_FILE"
  return 0
}

save_state() {
  mkdir -p "$STATE_DIR"
  local tmp
  tmp="$(mktemp "$STATE_FILE.XXXXXX")"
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
  mv -f "$tmp" "$STATE_FILE"
}

load_vm_list() {
  utm_automation list-vms || return 1
  VM_LIST="$UTM_REPLY"
  return 0
}

vm_name_by_id() {
  local want="$1" id name
  while IFS=$'\t' read -r id name; do
    if [[ "$id" == "$want" ]]; then
      printf '%s' "$name"
      return 0
    fi
  done <<<"$VM_LIST"
  return 1
}

vm_id_by_name() {
  local want="$1" id name found=""
  while IFS=$'\t' read -r id name; do
    if [[ "$name" == "$want" ]]; then
      if [[ -n "$found" ]]; then
        printf '%s' "$found"
        return 2
      fi
      found="$id"
    fi
  done <<<"$VM_LIST"
  if [[ -z "$found" ]]; then
    return 1
  fi
  printf '%s' "$found"
}

vm_status() {
  utm_automation vm-status "$1" || return 1
  trim "$UTM_REPLY"
}

require_stopped() {
  local id="$1" label="$2" status
  status="$(vm_status "$id")" || return 1
  case "$status" in
  stopped) return 0 ;;
  esac
  print_error "$label '$id' is not stopped (UTM reports '$status'); shut it down in UTM and try again"
  return 1
}

install_finished() {
  case "$1" in
  1 | 1.0 | 1.00 | 1.000 | 1.0000 | 100 | 100%) return 0 ;;
  esac
  return 1
}

describe_vm() {
  local id="$1" name
  if name="$(vm_name_by_id "$id")"; then
    printf '%s (%s)' "$name" "$id"
  else
    printf '%s' "$id"
  fi
}

verify_managed_vm() {
  local id="$1" expected_name="$2" label="$3" actual_name
  if ! actual_name="$(vm_name_by_id "$id")"; then
    print_error "The recorded $label $expected_name ($id) is gone from UTM; nothing was changed. Delete $STATE_FILE if you removed it in UTM yourself"
    return 1
  fi
  if [[ "$actual_name" != "$expected_name" ]]; then
    print_error "The recorded $label $expected_name ($id) is now named '$actual_name' in UTM; this state does not describe it any more, so nothing was changed"
    return 1
  fi
  return 0
}

confirm() {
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

stop_and_verify() {
  local id="$1" label="$2" attempt=0 status
  if status="$(vm_status "$id")" && [[ "$status" == "stopped" ]]; then
    return 0
  fi
  print_status "Stopping $label $(describe_vm "$id")"
  utm_automation stop "$id" || return 1
  while [[ "$attempt" -lt "$STOP_POLL_ATTEMPTS" ]]; do
    if status="$(vm_status "$id")" && [[ "$status" == "stopped" ]]; then
      print_status "$label $(describe_vm "$id") is stopped"
      return 0
    fi
    sleep "$STOP_POLL_SECONDS"
    attempt=$((attempt + 1))
  done
  print_error "$label $(describe_vm "$id") did not stop (UTM still reports '${status:-unknown}'); refusing to delete it"
  return 1
}

delete_managed_test_vm() {
  local id="$ST_TEST_ID" name="$ST_TEST_NAME"
  stop_and_verify "$id" "test VM" || return 1
  print_status "Deleting test VM $(describe_vm "$id")"
  utm_automation delete "$id" || return 1
  load_vm_list || return 1
  if vm_name_by_id "$id" >/dev/null; then
    print_error "UTM accepted the delete of $name ($id) but still lists it; the test VM was not removed"
    return 1
  fi
  ST_TEST_ID=""
  ST_TEST_NAME=""
  save_state
  print_status "Deleted test VM $name ($id)"
  return 0
}

clone_from_template() {
  local template_id="$ST_TEMPLATE_ID" template_name="$ST_TEMPLATE_NAME" id
  print_status "Cloning $template_name ($template_id) to test VM '$TEST_NAME'"
  if ! utm_automation duplicate "$template_id" "$TEST_NAME"; then
    print_error "The test VM was not created; the template $template_name ($template_id) is unchanged"
    return 1
  fi
  id="$(trim "$UTM_REPLY")"
  if [[ -z "$id" ]]; then
    print_error "UTM did not report the id of the new VM; refusing to record it as managed"
    return 1
  fi
  ST_TEST_NAME="$TEST_NAME"
  ST_TEST_ID="$id"
  save_state
  print_status "Created test VM $TEST_NAME ($id) from template $template_name"
}

cmd_create_template() {
  require_platform
  if [[ -z "$IPSW_PATH" ]]; then
    print_error "--ipsw-path is required: point it at a macOS IPSW you already have on disk"
    exit 2
  fi
  case "$IPSW_PATH" in
  /*) ;;
  *) IPSW_PATH="$PWD/$IPSW_PATH" ;;
  esac
  if [[ ! -f "$IPSW_PATH" ]]; then
    fail "IPSW '$IPSW_PATH' is not a regular file; nothing was created"
  fi
  if [[ ! -r "$IPSW_PATH" ]]; then
    fail "IPSW '$IPSW_PATH' is not readable; nothing was created"
  fi
  require_positive_integer "$MEMORY_MIB" "--memory-mib"
  require_positive_integer "$DISK_MIB" "--disk-mib"
  if [[ -z "$CPU_CORES" ]]; then
    CPU_CORES=$((HOST_CPUS / 2))
    if [[ "$CPU_CORES" -lt 1 ]]; then
      CPU_CORES=1
    fi
  else
    require_positive_integer "$CPU_CORES" "--cpu-cores"
  fi
  load_state
  if [[ -n "$ST_TEMPLATE_ID" ]]; then
    fail "This state already records template $ST_TEMPLATE_NAME ($ST_TEMPLATE_ID); the template is never overwritten. Delete $STATE_FILE if that VM is gone"
  fi
  load_vm_list || exit 1
  local existing="" rc=0
  existing="$(vm_id_by_name "$TEMPLATE_NAME")" || rc=$?
  case "$rc" in
  0) fail "A UTM virtual machine named '$TEMPLATE_NAME' already exists ($existing) but is not recorded in $STATE_FILE; refusing to touch it" ;;
  2) fail "More than one UTM virtual machine is named '$TEMPLATE_NAME'; refusing to guess which one to replace" ;;
  esac
  print_status "Creating template VM '$TEMPLATE_NAME' from $IPSW_PATH ($MEMORY_MIB MiB RAM, $CPU_CORES cores, $DISK_MIB MiB disk)"
  if ! utm_automation create-template-vm "$TEMPLATE_NAME" "$IPSW_PATH" "$MEMORY_MIB" "$CPU_CORES" "$DISK_MIB"; then
    fail "The template VM was not created; nothing to clean up"
  fi
  local id
  id="$(trim "$UTM_REPLY")"
  if [[ -z "$id" ]]; then
    fail "UTM did not report the id of the new template; refusing to record it as managed"
  fi
  ST_TEMPLATE_NAME="$TEMPLATE_NAME"
  ST_TEMPLATE_ID="$id"
  ST_TEMPLATE_PREPARED="false"
  save_state
  print_status "Created template VM $TEMPLATE_NAME ($id); recorded in $STATE_FILE"
  if ! utm_automation install "$id"; then
    fail "The template $TEMPLATE_NAME ($id) exists but its install did not start; delete it in UTM and remove $STATE_FILE before trying again"
  fi
  print_status "Installing macOS into $TEMPLATE_NAME ($id); this takes a while and UTM shows the progress"
  local attempt=0 progress=""
  while [[ "$attempt" -lt "$INSTALL_POLL_ATTEMPTS" ]]; do
    if ! utm_automation install-progress "$id"; then
      fail "The template $TEMPLATE_NAME ($id) exists but the install reported a failure; inspect it in UTM, delete it there, and remove $STATE_FILE before trying again"
    fi
    progress="$(trim "$UTM_REPLY")"
    if install_finished "$progress"; then
      break
    fi
    sleep "$INSTALL_POLL_SECONDS"
    attempt=$((attempt + 1))
  done
  if ! install_finished "$progress"; then
    fail "The macOS install in $TEMPLATE_NAME ($id) had not finished after $INSTALL_POLL_ATTEMPTS progress checks (last progress '${progress:-unknown}'); run 'mark-prepared' once it completes"
  fi
  print_status "macOS is installed in $TEMPLATE_NAME ($id); the template is NOT prepared yet"
  print_warning "Next: start $TEMPLATE_NAME in UTM, finish Setup Assistant, create the clean local user test, install nothing (no Nix, no Homebrew, no repo checkout, no secrets), shut the VM down, and run '$(basename "$0") mark-prepared'"
}

cmd_mark_prepared() {
  load_state
  if [[ -z "$ST_TEMPLATE_ID" ]]; then
    fail "No template is recorded in $STATE_FILE; run '$(basename "$0") create-template' first"
  fi
  load_vm_list || exit 1
  verify_managed_vm "$ST_TEMPLATE_ID" "$ST_TEMPLATE_NAME" "template" || exit 1
  require_stopped "$ST_TEMPLATE_ID" "template" || exit 1
  ST_TEMPLATE_PREPARED="true"
  save_state
  print_status "Template $ST_TEMPLATE_NAME ($ST_TEMPLATE_ID) is marked prepared; 'create-vm' clones it now"
}

cmd_create_vm() {
  load_state
  if [[ -z "$ST_TEMPLATE_ID" ]]; then
    fail "No template is recorded in $STATE_FILE; run '$(basename "$0") create-template' first"
  fi
  if [[ "$ST_TEMPLATE_PREPARED" != "true" ]]; then
    fail "Template $ST_TEMPLATE_NAME ($ST_TEMPLATE_ID) is not marked prepared; finish the clean baseline in UTM and run '$(basename "$0") mark-prepared' first"
  fi
  load_vm_list || exit 1
  verify_managed_vm "$ST_TEMPLATE_ID" "$ST_TEMPLATE_NAME" "template" || exit 1
  if [[ -n "$ST_TEST_ID" ]]; then
    verify_managed_vm "$ST_TEST_ID" "$ST_TEST_NAME" "test VM" || exit 1
    fail "Test VM $ST_TEST_NAME ($ST_TEST_ID) is already recorded; run '$(basename "$0") destroy' or '$(basename "$0") recreate' instead of creating a second one"
  fi
  local existing="" rc=0
  existing="$(vm_id_by_name "$TEST_NAME")" || rc=$?
  case "$rc" in
  0) fail "A UTM virtual machine named '$TEST_NAME' already exists ($existing) but is not recorded in $STATE_FILE; refusing to touch it" ;;
  2) fail "More than one UTM virtual machine is named '$TEST_NAME'; refusing to guess which one to clone over" ;;
  esac
  require_stopped "$ST_TEMPLATE_ID" "template" || exit 1
  clone_from_template
}

cmd_destroy() {
  load_state
  if [[ -z "$ST_TEST_ID" ]]; then
    fail "No test VM is recorded in $STATE_FILE; nothing to destroy"
  fi
  load_vm_list || exit 1
  verify_managed_vm "$ST_TEST_ID" "$ST_TEST_NAME" "test VM" || exit 1
  if [[ "$ST_TEST_ID" == "$ST_TEMPLATE_ID" ]]; then
    fail "The recorded test VM id matches the recorded template id ($ST_TEMPLATE_ID); refusing to delete the template"
  fi
  print_status "Target: test VM $(describe_vm "$ST_TEST_ID")"
  if [[ -n "$ST_TEMPLATE_ID" ]]; then
    print_warning "Deleting a UTM virtual machine removes its disk image and everything in it; the template $(describe_vm "$ST_TEMPLATE_ID") is not touched"
  else
    print_warning "Deleting a UTM virtual machine removes its disk image and everything in it"
  fi
  confirm "Delete test VM '$ST_TEST_NAME' ($ST_TEST_ID)?" || exit 1
  delete_managed_test_vm || exit 1
}

cmd_recreate() {
  load_state
  if [[ -z "$ST_TEMPLATE_ID" ]]; then
    fail "No template is recorded in $STATE_FILE; run '$(basename "$0") create-template' first"
  fi
  if [[ "$ST_TEMPLATE_PREPARED" != "true" ]]; then
    fail "Template $ST_TEMPLATE_NAME ($ST_TEMPLATE_ID) is not marked prepared; nothing was deleted"
  fi
  load_vm_list || exit 1
  verify_managed_vm "$ST_TEMPLATE_ID" "$ST_TEMPLATE_NAME" "template" || exit 1
  require_stopped "$ST_TEMPLATE_ID" "template" || exit 1
  if [[ -n "$ST_TEST_ID" ]]; then
    verify_managed_vm "$ST_TEST_ID" "$ST_TEST_NAME" "test VM" || exit 1
    print_status "Target: delete test VM $(describe_vm "$ST_TEST_ID"), then clone template $ST_TEMPLATE_NAME ($ST_TEMPLATE_ID) to '$TEST_NAME'"
  else
    print_status "Target: no test VM is recorded, so clone template $ST_TEMPLATE_NAME ($ST_TEMPLATE_ID) to '$TEST_NAME'"
  fi
  print_warning "Everything inside the test VM is lost; the template is not touched"
  confirm "Recreate test VM '$TEST_NAME' from template '$ST_TEMPLATE_NAME'?" || exit 1
  if [[ -n "$ST_TEST_ID" ]]; then
    delete_managed_test_vm || exit 1
  fi
  clone_from_template || exit 1
}

case "$COMMAND" in
create-template)
  cmd_create_template
  ;;
mark-prepared)
  cmd_mark_prepared
  ;;
create-vm)
  cmd_create_vm
  ;;
destroy)
  cmd_destroy
  ;;
recreate)
  cmd_recreate
  ;;
*)
  print_error "Unknown command: $COMMAND"
  echo "Use -h or --help for usage information"
  exit 2
  ;;
esac
