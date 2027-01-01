#!/bin/bash
set +x

set -euo pipefail

#include printing-and-output
#include args-and-help
#include utm-macos-automation
#include utm-macos-test-support
#include utm-macos-lifecycle
#include utm-macos-guest

readonly DEFAULT_TEMPLATE_NAME="utm-macos-template"
readonly DEFAULT_TEST_NAME="utm-macos-test"
readonly DEFAULT_MEMORY_MIB="8192"
readonly DEFAULT_DISK_MIB="65536"
readonly AUTOMATED_MINIMUM_MACOS_MAJOR="27"

# UTM_MACOS_TEST_OSASCRIPT and UTM_MACOS_TEST_STATE_DIR exist for this script's
# own test harness; neither is a supported runtime knob. The poll intervals are
# harness-only for the same reason.
readonly UTM_OSASCRIPT="${UTM_MACOS_TEST_OSASCRIPT:-osascript}"
readonly STATE_DIR="${UTM_MACOS_TEST_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/utm-macos-test}"
readonly STATE_FILE="${STATE_DIR}/state"
readonly INSTALL_POLL_SECONDS="${UTM_MACOS_TEST_INSTALL_POLL_SECONDS:-5}"
readonly INSTALL_POLL_ATTEMPTS="${UTM_MACOS_TEST_INSTALL_POLL_ATTEMPTS:-1440}"
readonly INSTALL_QUIET_CHECKS="${UTM_MACOS_TEST_INSTALL_QUIET_CHECKS:-6}"
readonly STOP_POLL_SECONDS="${UTM_MACOS_TEST_STOP_POLL_SECONDS:-2}"
readonly STOP_POLL_ATTEMPTS="${UTM_MACOS_TEST_STOP_POLL_ATTEMPTS:-30}"
readonly START_POLL_SECONDS="${UTM_MACOS_TEST_START_POLL_SECONDS:-2}"
readonly START_POLL_ATTEMPTS="${UTM_MACOS_TEST_START_POLL_ATTEMPTS:-60}"
readonly IP_POLL_SECONDS="${UTM_MACOS_TEST_IP_POLL_SECONDS:-5}"
readonly IP_POLL_ATTEMPTS="${UTM_MACOS_TEST_IP_POLL_ATTEMPTS:-60}"

COMMAND=""
TEMPLATE_NAME="$DEFAULT_TEMPLATE_NAME"
TEST_NAME="$DEFAULT_TEST_NAME"
MEMORY_MIB="$DEFAULT_MEMORY_MIB"
DISK_MIB="$DEFAULT_DISK_MIB"
CPU_CORES=""

args_description "Manage the throwaway macOS test VM this repository's Darwin bootstrap test runs in. 'create-template' has UTM create an Apple-backend macOS VM and install the latest compatible Apple image into it, with no IPSW to supply; the resulting template is a never-booted baseline. 'create-vm' clones that baseline into the disposable test VM, 'provision-vm' starts the clone once with utmctl first-boot provisioning (auto-login and Remote Login for user 'test'), 'start-vm' boots an already provisioned VM, 'vm-ip' prints the IPv4 address UTM reports for it, and 'destroy'/'recreate' remove it. Creation, cloning and provisioning need macOS 27 or newer on the host and UTM 5.0.9 or newer. DESTRUCTIVE commands print their target and require interactive confirmation, and only ever touch VMs this state file records by id. Never stores a password or private key."
args_example "$(basename "$0") create-template"
args_example "$(basename "$0") create-vm"
args_example "$(basename "$0") provision-vm"
args_example "$(basename "$0") vm-ip"
args_example "$(basename "$0") recreate"
args_positional "COMMAND" COMMAND "One of: create-template, create-vm, provision-vm, start-vm, vm-ip, destroy, recreate" required

args_value "" "--template-name" TEMPLATE_NAME "NAME" "Template VM name (default $DEFAULT_TEMPLATE_NAME)"
args_value "" "--vm-name" TEST_NAME "NAME" "Test VM name (default $DEFAULT_TEST_NAME)"
args_value "" "--memory-mib" MEMORY_MIB "MIB" "Template memory in MiB (default $DEFAULT_MEMORY_MIB)"
args_value "" "--disk-mib" DISK_MIB "MIB" "Template disk size in MiB (default $DEFAULT_DISK_MIB)"
args_value "" "--cpu-cores" CPU_CORES "COUNT" "Template CPU cores (default: half the host's physical cores, at least 1)"

args_parse "$@" || {
  rc=$?
  exit "$(args_rc "$rc")"
}

fail() {
  print_error "$1"
  exit 1
}

load_state() {
  utm_state_load "$STATE_FILE"
  utm_state_reject_legacy || exit 1
}

save_state() {
  utm_state_save "$STATE_DIR" "$STATE_FILE"
}

delete_managed_test_vm() {
  local id="$ST_TEST_ID" name="$ST_TEST_NAME"
  utm_stop_and_verify "$id" "test VM" "$STOP_POLL_SECONDS" "$STOP_POLL_ATTEMPTS" || return 1
  print_status "Deleting test VM $(utm_describe_vm "$id")"
  utm_automation delete "$id" || return 1
  utm_vm_list_load || return 1
  if utm_vm_name_by_id "$id" >/dev/null; then
    print_error "UTM accepted the delete of $name ($id) but still lists it; the test VM was not removed"
    return 1
  fi
  ST_TEST_ID=""
  ST_TEST_NAME=""
  ST_TEST_PROVISION=""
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
  id="$(utm_trim "$UTM_REPLY")"
  if [[ -z "$id" ]]; then
    print_error "UTM did not report the id of the new VM; refusing to record it as managed"
    return 1
  fi
  ST_TEST_NAME="$TEST_NAME"
  ST_TEST_ID="$id"
  ST_TEST_PROVISION="pending"
  save_state
  print_status "Created test VM $TEST_NAME ($id) from template $template_name"
}

require_automated_host() {
  utm_require_platform "$AUTOMATED_MINIMUM_MACOS_MAJOR" || exit 1
  utm_require_utm_version 5 0 9 "$1" || exit 1
}

cmd_create_template() {
  require_automated_host "creating and installing the macOS template without an IPSW"
  utm_require_positive_integer "$MEMORY_MIB" "--memory-mib" || exit 2
  utm_require_positive_integer "$DISK_MIB" "--disk-mib" || exit 2
  if [[ -z "$CPU_CORES" ]]; then
    CPU_CORES=$((HOST_CPUS / 2))
    if [[ "$CPU_CORES" -lt 1 ]]; then
      CPU_CORES=1
    fi
  else
    utm_require_positive_integer "$CPU_CORES" "--cpu-cores" || exit 2
  fi
  load_state
  if [[ -n "$ST_TEMPLATE_ID" ]]; then
    fail "This state already records template $ST_TEMPLATE_NAME ($ST_TEMPLATE_ID); the template is never overwritten. Delete $STATE_FILE if that VM is gone"
  fi
  utm_vm_list_load || exit 1
  local existing="" rc=0
  existing="$(utm_vm_id_by_name "$TEMPLATE_NAME")" || rc=$?
  case "$rc" in
  0) fail "A UTM virtual machine named '$TEMPLATE_NAME' already exists ($existing) but is not recorded in $STATE_FILE; refusing to touch it" ;;
  2) fail "More than one UTM virtual machine is named '$TEMPLATE_NAME'; refusing to guess which one to replace" ;;
  esac
  print_status "Creating template VM '$TEMPLATE_NAME' with no IPSW ($MEMORY_MIB MiB RAM, $CPU_CORES cores, $DISK_MIB MiB disk)"
  if ! utm_automation create-template-vm "$TEMPLATE_NAME" "$MEMORY_MIB" "$CPU_CORES" "$DISK_MIB"; then
    fail "The template VM was not created; nothing to clean up"
  fi
  local id status
  id="$(utm_trim "$UTM_REPLY")"
  if [[ -z "$id" ]]; then
    fail "UTM did not report the id of the new template; refusing to record it as managed"
  fi
  ST_TEMPLATE_NAME="$TEMPLATE_NAME"
  ST_TEMPLATE_ID="$id"
  save_state
  print_status "Created template VM $TEMPLATE_NAME ($id); recorded in $STATE_FILE"
  if ! utm_automation install "$id"; then
    fail "The template $TEMPLATE_NAME ($id) exists but its install did not start; delete it in UTM and remove $STATE_FILE before trying again"
  fi
  print_status "Installing macOS into $TEMPLATE_NAME ($id). UTM downloads the latest compatible Apple image itself, so progress can sit at 0 until that download finishes; this takes a while"
  local install_rc=0
  utm_install_wait "$id" "template" "$INSTALL_POLL_SECONDS" "$INSTALL_POLL_ATTEMPTS" "$INSTALL_QUIET_CHECKS" || install_rc=$?
  case "$install_rc" in
  0) ;;
  2) fail "The macOS install in $TEMPLATE_NAME ($id) stopped before completing; inspect it in UTM, delete it there, and remove $STATE_FILE before trying again" ;;
  3) fail "The macOS install in $TEMPLATE_NAME ($id) had not finished after $INSTALL_POLL_ATTEMPTS install-state checks; let it finish in UTM, then run '$(basename "$0") create-template' again only after deleting that VM and $STATE_FILE" ;;
  *) fail "The install status of template $TEMPLATE_NAME ($id) could not be read, so it is unknown and UTM's install task may still be running. The template is still recorded in $STATE_FILE; inspect it in UTM before deleting it or trying again" ;;
  esac
  status="$(utm_vm_status "$id")" || fail "Could not read the status of template $TEMPLATE_NAME ($id) after the install"
  if [[ "$status" != "stopped" ]]; then
    fail "Template $TEMPLATE_NAME ($id) is '$status' after the install, but a baseline is only ever recorded for a stopped, never-booted template; shut it down in UTM and delete it with $STATE_FILE before trying again"
  fi
  ST_TEMPLATE_BASELINE="installed"
  save_state
  print_status "macOS is installed in $TEMPLATE_NAME ($id) and the stopped, never-booted template is recorded as the baseline"
  print_status "Nothing boots this template. 'create-vm' clones it, and 'provision-vm' performs the clone's single first boot"
}

cmd_create_vm() {
  load_state
  utm_state_require_baseline || exit 1
  require_automated_host "cloning the installed template"
  utm_vm_list_load || exit 1
  utm_verify_managed_vm "$ST_TEMPLATE_ID" "$ST_TEMPLATE_NAME" "template" || exit 1
  if [[ -n "$ST_TEST_ID" ]]; then
    utm_verify_managed_vm "$ST_TEST_ID" "$ST_TEST_NAME" "test VM" || exit 1
    fail "Test VM $ST_TEST_NAME ($ST_TEST_ID) is already recorded; run '$(basename "$0") destroy' or '$(basename "$0") recreate' instead of creating a second one"
  fi
  local existing="" rc=0
  existing="$(utm_vm_id_by_name "$TEST_NAME")" || rc=$?
  case "$rc" in
  0) fail "A UTM virtual machine named '$TEST_NAME' already exists ($existing) but is not recorded in $STATE_FILE; refusing to touch it" ;;
  2) fail "More than one UTM virtual machine is named '$TEST_NAME'; refusing to guess which one to clone over" ;;
  esac
  utm_require_stopped "$ST_TEMPLATE_ID" "template" || exit 1
  clone_from_template
}

cmd_provision_vm() {
  load_state
  if [[ -z "$ST_TEST_ID" ]]; then
    fail "No test VM is recorded in $STATE_FILE; run '$(basename "$0") create-vm' first"
  fi
  require_automated_host "provisioning a clone on its first boot"
  utm_vm_list_load || exit 1
  utm_verify_managed_vm "$ST_TEST_ID" "$ST_TEST_NAME" "test VM" || exit 1
  if [[ "$ST_TEST_ID" == "$ST_TEMPLATE_ID" ]]; then
    fail "The recorded test VM id matches the recorded template id ($ST_TEMPLATE_ID); refusing to provision the template"
  fi
  case "$ST_TEST_PROVISION" in
  done)
    fail "Test VM $ST_TEST_NAME ($ST_TEST_ID) is already provisioned; first-boot provisioning is never attempted twice"
    ;;
  running | failed)
    fail "Test VM $ST_TEST_NAME ($ST_TEST_ID) records provisioning state '$ST_TEST_PROVISION' from an earlier attempt; a partially provisioned clone is never retried. Delete it with '$(basename "$0") destroy' or start over with '$(basename "$0") recreate'"
    ;;
  esac
  if ! utm_require_stopped "$ST_TEST_ID" "test VM"; then
    fail "Test VM $ST_TEST_NAME ($ST_TEST_ID) was already booted without provisioning, so it is no longer a fresh clone; recreate it instead of provisioning it now"
  fi
  ST_TEST_PROVISION="running"
  save_state
  if ! utm_guest_provision "$ST_TEST_ID"; then
    ST_TEST_PROVISION="failed"
    save_state
    exit 1
  fi
  ST_TEST_PROVISION="done"
  save_state
}

cmd_start_vm() {
  load_state
  if [[ -z "$ST_TEST_ID" ]]; then
    fail "No test VM is recorded in $STATE_FILE; run '$(basename "$0") create-vm' first"
  fi
  utm_vm_list_load || exit 1
  utm_verify_managed_vm "$ST_TEST_ID" "$ST_TEST_NAME" "test VM" || exit 1
  if [[ "$ST_TEST_ID" == "$ST_TEMPLATE_ID" ]]; then
    fail "The recorded test VM id matches the recorded template id ($ST_TEMPLATE_ID); refusing to start the template"
  fi
  if [[ "$ST_TEST_PROVISION" == "pending" ]]; then
    fail "Test VM $ST_TEST_NAME ($ST_TEST_ID) has never been provisioned; run '$(basename "$0") provision-vm' instead, which performs the clone's one first boot"
  fi
  utm_vm_start "$ST_TEST_ID" "test VM" "$START_POLL_SECONDS" "$START_POLL_ATTEMPTS" || exit 1
}

cmd_vm_ip() {
  load_state
  if [[ -z "$ST_TEST_ID" ]]; then
    fail "No test VM is recorded in $STATE_FILE; run '$(basename "$0") create-vm' first"
  fi
  utm_vm_list_load || exit 1
  utm_verify_managed_vm "$ST_TEST_ID" "$ST_TEST_NAME" "test VM" || exit 1
  if [[ "$ST_TEST_ID" == "$ST_TEMPLATE_ID" ]]; then
    fail "The recorded test VM id matches the recorded template id ($ST_TEMPLATE_ID); refusing to query the template"
  fi
  local status
  status="$(utm_vm_status "$ST_TEST_ID")" || exit 1
  if [[ "$status" != "started" ]]; then
    fail "Test VM $ST_TEST_NAME ($ST_TEST_ID) is '$status'; start it with '$(basename "$0") provision-vm' or '$(basename "$0") start-vm' before asking UTM for its address"
  fi
  local address="" ip_rc=0
  if address="$(utm_vm_wait_ipv4 "$ST_TEST_ID" "test VM" "$IP_POLL_SECONDS" "$IP_POLL_ATTEMPTS")"; then
    printf '%s\n' "$address"
    return 0
  else
    ip_rc=$?
  fi
  case "$ip_rc" in
  2) fail "UTM cannot report IP addresses for test VM $ST_TEST_NAME ($ST_TEST_ID); the query itself failed (see the automation error above), which usually means the installed UTM does not script it or the guest never answered" ;;
  *) fail "UTM reported no IPv4 address for test VM $ST_TEST_NAME ($ST_TEST_ID) after $IP_POLL_ATTEMPTS checks; the guest may still be booting, so retry, and never weaken SSH host verification to work around a missing address" ;;
  esac
}

cmd_destroy() {
  load_state
  if [[ -z "$ST_TEST_ID" ]]; then
    fail "No test VM is recorded in $STATE_FILE; nothing to destroy"
  fi
  utm_vm_list_load || exit 1
  utm_verify_managed_vm "$ST_TEST_ID" "$ST_TEST_NAME" "test VM" || exit 1
  if [[ "$ST_TEST_ID" == "$ST_TEMPLATE_ID" ]]; then
    fail "The recorded test VM id matches the recorded template id ($ST_TEMPLATE_ID); refusing to delete the template"
  fi
  print_status "Target: test VM $(utm_describe_vm "$ST_TEST_ID")"
  if [[ -n "$ST_TEMPLATE_ID" ]]; then
    print_warning "Deleting a UTM virtual machine removes its disk image and everything in it; the template $(utm_describe_vm "$ST_TEMPLATE_ID") is not touched"
  else
    print_warning "Deleting a UTM virtual machine removes its disk image and everything in it"
  fi
  utm_confirm "Delete test VM '$ST_TEST_NAME' ($ST_TEST_ID)?" || exit 1
  delete_managed_test_vm || exit 1
}

cmd_recreate() {
  load_state
  utm_state_require_baseline || exit 1
  require_automated_host "recreating the test VM"
  utm_vm_list_load || exit 1
  utm_verify_managed_vm "$ST_TEMPLATE_ID" "$ST_TEMPLATE_NAME" "template" || exit 1
  utm_require_stopped "$ST_TEMPLATE_ID" "template" || exit 1
  if [[ -n "$ST_TEST_ID" ]]; then
    utm_verify_managed_vm "$ST_TEST_ID" "$ST_TEST_NAME" "test VM" || exit 1
    print_status "Target: delete test VM $(utm_describe_vm "$ST_TEST_ID"), then clone template $ST_TEMPLATE_NAME ($ST_TEMPLATE_ID) to '$TEST_NAME'"
  else
    print_status "Target: no test VM is recorded, so clone template $ST_TEMPLATE_NAME ($ST_TEMPLATE_ID) to '$TEST_NAME'"
  fi
  print_warning "Everything inside the test VM is lost, and a fresh clone needs '$(basename "$0") provision-vm' before it boots; the template is not touched"
  utm_confirm "Recreate test VM '$TEST_NAME' from template '$ST_TEMPLATE_NAME'?" || exit 1
  if [[ -n "$ST_TEST_ID" ]]; then
    delete_managed_test_vm || exit 1
  fi
  clone_from_template || exit 1
}

case "$COMMAND" in
create-template)
  cmd_create_template
  ;;
create-vm)
  cmd_create_vm
  ;;
provision-vm)
  cmd_provision_vm
  ;;
start-vm)
  cmd_start_vm
  ;;
vm-ip)
  cmd_vm_ip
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
