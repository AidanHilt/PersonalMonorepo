#!/bin/bash
set +x

set -euo pipefail

#include printing-and-output
#include args-and-help
#include utm-macos-automation
#include utm-macos-test-support
#include utm-macos-lifecycle
#include utm-macos-guest
#include utm-macos-share
#include utm-macos-endpoint
#include utm-macos-monitor

readonly DEFAULT_TEST_NAME="utm-macos-test"
readonly DEFAULT_FLAKE_DIR="nix/mono-flake-refactor"
readonly AUTOMATED_MINIMUM_MACOS_MAJOR="27"

readonly UTM_OSASCRIPT="${UTM_MACOS_E2E_OSASCRIPT:-osascript}"
readonly STATE_DIR="${UTM_MACOS_E2E_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/utm-macos-test}"
readonly STATE_FILE="${STATE_DIR}/state"
readonly RUN_LOG_DIR="${STATE_DIR}/runs"
readonly PROVISION_SETTLE_SECONDS="${UTM_MACOS_E2E_SETTLE_SECONDS:-3}"
readonly GUI_SETTLE_SECONDS="${UTM_MACOS_E2E_GUI_SETTLE_SECONDS:-60}"
readonly ENDPOINT_POLL_SECONDS="${UTM_MACOS_E2E_ENDPOINT_POLL_SECONDS:-5}"
readonly ENDPOINT_POLL_ATTEMPTS="${UTM_MACOS_E2E_ENDPOINT_POLL_ATTEMPTS:-120}"
readonly STOP_POLL_SECONDS="${UTM_MACOS_E2E_STOP_POLL_SECONDS:-2}"
readonly STOP_POLL_ATTEMPTS="${UTM_MACOS_E2E_STOP_POLL_ATTEMPTS:-30}"

COMMAND=""
BRANCH=""
RUN_ID=""
FLAKE_DIR="$DEFAULT_FLAKE_DIR"
SSH_KEY=""
KEEP_SHARE="false"
NO_SAY="false"
SHARE_DIR_IN=""
SHARE_ROOT="${UTM_MACOS_E2E_SHARE_ROOT:-${TMPDIR:-/tmp}/utm-macos-e2e}"
GUEST_SHARE_ROOT="${UTM_MACOS_E2E_GUEST_SHARE_ROOT:-/Volumes/My Shared Files}"
BRIDGE_INTERFACE="${UTM_MACOS_E2E_BRIDGE_INTERFACE:-}"
ROUTE_TOOL="${UTM_MACOS_E2E_ROUTE:-/sbin/route}"
RUN_LOG=""
MONITOR_SSH="${UTM_MACOS_E2E_SSH:-/usr/bin/ssh}"
MONITOR_SAY="${UTM_MACOS_E2E_SAY:-/usr/bin/say}"
MONITOR_POLL_SECONDS="${UTM_MACOS_E2E_MONITOR_POLL_SECONDS:-15}"
MONITOR_TIMEOUT_SECONDS="${UTM_MACOS_E2E_MONITOR_TIMEOUT_SECONDS:-14400}"

args_description "Run one end-to-end disposable macOS test of this repository's Darwin bootstrap. 'run' clones the never-booted UTM template, bridges the stopped clone's one network interface to a host interface before it first boots, registers a fresh private per-run shared directory with that clone, provisions the clone's first boot with utmctl (auto-login and Remote Login for user 'test'), waits 60 seconds once, asks the guest to open System Settings at Full Disk Access, speaks 'Enable Terminal Full Disk Access', requires you to confirm on this host that Terminal was enabled there and reopened, brings Terminal back, types a fixed bootstrap into it, and then monitors the run over SSH that trusts only the guest's own host key. That bootstrap asks the guest's own sshd for its host key with a bare TCP connection to its own loopback, and publishes that key together with the address the guest's default route gives it through the per-run share; this host never reads UTM's address for a bridged clone, never uses ssh-keyscan and never trusts on first use. 'status' prints the tail of a run's host log. 'cleanup' removes a finished run's shared directory. Needs macOS 27 or newer on the host and UTM 5.0.9 or newer. The guest prompts stay interactive; nothing here answers them for you, and no password or private key is ever stored, logged or shared."
args_example "$(basename "$0") run --branch utm-test"
args_example "$(basename "$0") status --run-id utm-20250101T000000Z"
args_example "$(basename "$0") cleanup --share-dir /var/folders/xy/T/utm-macos-e2e.abc123"
args_positional "COMMAND" COMMAND "One of: run, status, cleanup" required

args_value "" "--branch" BRANCH "BRANCH" "Pushed branch the guest bootstrap installs from (run)"
args_value "" "--run-id" RUN_ID "ID" "Identifier for this run (run/status); default is a UTC timestamp"
args_value "" "--flake-dir" FLAKE_DIR "DIR" "Flake directory the installer is pointed at (default $DEFAULT_FLAKE_DIR)"
args_value "" "--share-root" SHARE_ROOT "DIR" "Host directory the per-run shared directory is created under"
args_value "" "--bridge-interface" BRIDGE_INTERFACE "IFACE" "Host interface the clone's network is bridged to (default: the interface carrying the host's default route)"
args_value "" "--guest-share-root" GUEST_SHARE_ROOT "DIR" "Directory UTM mounts shared directories under inside the guest"
args_value "" "--ssh-key" SSH_KEY "PATH" "Private key ssh offers to the guest (default: your agent and ~/.ssh keys)"
args_value "" "--share-dir" SHARE_DIR_IN "DIR" "Shared directory to remove (cleanup)"
args_value "" "--monitor-timeout-seconds" MONITOR_TIMEOUT_SECONDS "SECONDS" "Stop monitoring after this long (default $MONITOR_TIMEOUT_SECONDS)"
args_flag "" "--keep-share" KEEP_SHARE "Keep the per-run shared directory after a successful run"
args_flag "" "--no-say" NO_SAY "Do not speak stage announcements"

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

valid_identifier() {
  case "$1" in
  '' | -* | . | .. | *..* | *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  [[ "${#1}" -le 64 ]]
}

valid_ref() {
  case "$1" in
  '' | -* | . | .. | /* | */ | *..* | *[!A-Za-z0-9._/-]*) return 1 ;;
  esac
}

# Timing knobs are whole seconds; a fractional or empty value would make every
# wait and every poll unbounded. The monitor's own knobs must additionally be
# positive, because a zero poll interval or a zero deadline bounds nothing.
require_seconds() {
  local value="$1" label="$2"
  case "$value" in
  '' | *[!0-9]*)
    fail "$label must be a whole number of seconds, got '$value'"
    ;;
  esac
}

require_positive_seconds() {
  local value="$1" label="$2"
  case "$value" in
  '' | *[!0-9]* | 0)
    fail "$label must be a positive whole number of seconds, got '$value'"
    ;;
  esac
}

delete_managed_test_vm() {
  local id="$ST_TEST_ID" name="$ST_TEST_NAME"
  utm_stop_and_verify "$id" "test VM" "$STOP_POLL_SECONDS" "$STOP_POLL_ATTEMPTS" || return 1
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
  utm_monitor_log "Deleted test VM $name ($id)"
  return 0
}

ensure_fresh_clone() {
  if [[ -n "$ST_TEST_ID" ]]; then
    utm_vm_list_load || return 1
    utm_verify_managed_vm "$ST_TEST_ID" "$ST_TEST_NAME" "test VM" || return 1
    print_status "Target: delete test VM $(utm_describe_vm "$ST_TEST_ID") and clone template $ST_TEMPLATE_NAME ($ST_TEMPLATE_ID) to '$DEFAULT_TEST_NAME'"
    print_warning "Everything inside the test VM is lost; the template is not touched"
    utm_confirm "Recreate test VM '$ST_TEST_NAME' from template '$ST_TEMPLATE_NAME'?" || return 1
    delete_managed_test_vm || return 1
  fi
  utm_clone_template "$ST_TEMPLATE_ID" "$ST_TEMPLATE_NAME" "$DEFAULT_TEST_NAME" || return 1
  ST_TEST_NAME="$DEFAULT_TEST_NAME"
  ST_TEST_ID="$UTM_CLONE_ID"
  ST_TEST_PROVISION="pending"
  save_state
  utm_monitor_log "Cloned template $ST_TEMPLATE_NAME ($ST_TEMPLATE_ID) to test VM $ST_TEST_NAME ($ST_TEST_ID)"
  return 0
}

# Waits, boundedly, for the guest to publish one record carrying both the host
# public key it generated and the address its own default route gave it. No
# address is taken from UTM's view of a bridged clone, from ARP, from
# ssh-keyscan or from trust on first use.
wait_for_guest_endpoint() {
  local attempt=0 rc=0 phase="" saw_phase="false" saw_activity="false"
  local file="$SHARE_DIR/$SHARE_GUEST_ENDPOINT_FILE" tmp="$SHARE_DIR/$SHARE_GUEST_ENDPOINT_TMP"
  while [[ "$attempt" -lt "$ENDPOINT_POLL_ATTEMPTS" ]]; do
    rc=0
    if phase="$(utm_endpoint_read_bootstrap_phase "$SHARE_DIR")"; then
      saw_phase="true"
      case "$phase" in
      failed-*)
        utm_monitor_log_error "The guest bootstrap stopped at '$phase' before it published an endpoint, so nothing connected to the guest; inspect the VM window and $SHARE_DIR/bootstrap.log"
        return 1
        ;;
      esac
    else
      rc=$?
      if [[ "$rc" -eq 2 ]]; then
        return 1
      fi
    fi
    if [[ -e "$file" || -e "$tmp" ]]; then
      saw_activity="true"
    fi
    rc=0
    utm_endpoint_read_guest_endpoint "$RUN_ID" "$ST_TEST_ID" "$SHARE_DIR" || rc=$?
    case "$rc" in
    0) return 0 ;;
    2) return 1 ;;
    esac
    if [[ "$attempt" -eq 0 ]]; then
      utm_monitor_log "Waiting for the guest to publish its own ssh-ed25519 host public key and the IPv4 address of its default-route interface through $SHARE_DIR"
    fi
    sleep "$ENDPOINT_POLL_SECONDS"
    attempt=$((attempt + 1))
  done
  if [[ "$saw_phase" != "true" && "$saw_activity" != "true" ]]; then
    utm_monitor_log_error "The guest never started the fixed bootstrap: no bootstrap.phase and no endpoint record appeared in $SHARE_DIR after $ENDPOINT_POLL_ATTEMPTS checks. The shared directory is probably not mounted in the guest or the Terminal never opened, nothing connected to the guest, and no address or key was accepted from any other source"
    return 1
  fi
  utm_monitor_log_error "The guest published no usable endpoint record in $file after $ENDPOINT_POLL_ATTEMPTS checks (guest bootstrap phase '${phase:-unknown}'); nothing connected to the guest, and no address or key was accepted from any other source"
  return 1
}

cmd_run() {
  local say_wanted="true"
  if [[ "$NO_SAY" == "true" ]]; then
    say_wanted="false"
  fi
  valid_ref "$BRANCH" || fail "Invalid branch '$BRANCH': use characters A-Za-z0-9._/- only"
  if [[ "$FLAKE_DIR" != "$DEFAULT_FLAKE_DIR" ]]; then
    fail "A UTM test run requires the $DEFAULT_FLAKE_DIR flake directory; '$FLAKE_DIR' was refused"
  fi
  if [[ -z "$RUN_ID" ]]; then
    RUN_ID="utm-$(date -u +%Y%m%dT%H%M%SZ)"
  fi
  valid_identifier "$RUN_ID" || fail "Invalid run id '$RUN_ID': use 1-64 characters of A-Za-z0-9._-"
  require_seconds "$PROVISION_SETTLE_SECONDS" "The provision settle time"
  require_seconds "$GUI_SETTLE_SECONDS" "The pre-GUI settle time"
  require_seconds "$ENDPOINT_POLL_SECONDS" "The endpoint poll interval"
  if ! utm_require_positive_integer "$ENDPOINT_POLL_ATTEMPTS" "The endpoint attempt count"; then
    exit 1
  fi
  require_seconds "$STOP_POLL_SECONDS" "The stop poll interval"
  require_positive_seconds "$MONITOR_POLL_SECONDS" "The monitor poll interval"
  require_positive_seconds "$MONITOR_TIMEOUT_SECONDS" "The monitor timeout"
  local key_rc=0
  if [[ -n "$SSH_KEY" ]]; then
    utm_guest_verify_key "$SSH_KEY" || key_rc=$?
    if [[ "$key_rc" -eq 2 ]]; then
      exit 1
    fi
  fi
  utm_require_platform "$AUTOMATED_MINIMUM_MACOS_MAJOR" || exit 1
  utm_require_utm_version 5 0 9 "the image-less template, first-boot provisioning and guest input this run needs" || exit 1
  load_state
  utm_state_require_baseline || exit 1
  utm_monitor_log_open "$RUN_LOG_DIR/$RUN_ID.log" || fail "Could not open the run log under $RUN_LOG_DIR"
  RUN_LOG="$MONITOR_LOG"
  utm_monitor_say_init "$say_wanted"
  utm_monitor_log "Starting UTM macOS end-to-end run $RUN_ID on branch $BRANCH ($FLAKE_DIR); host log: $RUN_LOG"
  utm_monitor_log "Trust model: UTM, this host, the invoking user and the private per-run shared directory are trusted. The guest host key is accepted only from that share, never from ssh-keyscan or from an address, and every SSH connection pins it with StrictHostKeyChecking=yes. There is no fingerprint prompt."
  if ! BRIDGE_INTERFACE="$(utm_bridge_select_interface "$BRIDGE_INTERFACE" "$ROUTE_TOOL")"; then
    utm_monitor_log_error "No host interface could be chosen to bridge the clone's network to, so nothing was cloned, provisioned or typed into a guest, and the template and this host's own network configuration are untouched"
    exit 1
  fi
  utm_monitor_log "Bridged networking: the fresh clone is bridged to the host interface $BRIDGE_INTERFACE before its first boot, and this host's own DNS and network configuration are not changed"
  ensure_fresh_clone || exit 1
  if ! utm_bridge_configure_clone "$ST_TEST_ID" "$BRIDGE_INTERFACE"; then
    utm_monitor_log_error "The fresh clone could not be shown to be bridged to $BRIDGE_INTERFACE, so it was never provisioned and no guest keystroke was typed; the template and this host's own network configuration are untouched"
    exit 1
  fi
  utm_share_create "$SHARE_ROOT" "$RUN_ID" || exit 1
  utm_share_bind_clone "$ST_TEST_ID" || exit 1
  printf '%s\n' "$RUN_ID" >"$SHARE_DIR/run-id" || exit 1
  printf '%s\n' "$BRANCH" >"$SHARE_DIR/branch" || exit 1
  printf '%s\n' "$FLAKE_DIR" >"$SHARE_DIR/flake-dir" || exit 1
  chmod 644 "$SHARE_DIR/run-id" "$SHARE_DIR/branch" "$SHARE_DIR/flake-dir" || exit 1
  local guest_share=""
  guest_share="$GUEST_SHARE_ROOT/$(basename "$SHARE_DIR")"
  utm_guest_share_payload "$SHARE_DIR" "$guest_share/bootstrap.sh" || exit 1
  utm_share_register "$ST_TEST_ID" || exit 1
  utm_monitor_say "Enter password"
  if ! utm_guest_provision "$ST_TEST_ID"; then
    ST_TEST_PROVISION="failed"
    save_state
    utm_monitor_log_error "First-boot provisioning failed; the clone is recorded as unprovisioned and is never retried. Delete it and start a new run"
    exit 1
  fi
  ST_TEST_PROVISION="done"
  save_state
  utm_monitor_log "Waiting $GUI_SETTLE_SECONDS seconds once before the first guest keystroke: the guest's desktop cannot be detected from here, so this fixed delay is not evidence that it is ready"
  if [[ "$GUI_SETTLE_SECONDS" -gt 0 ]]; then
    sleep "$GUI_SETTLE_SECONDS"
  fi
  local command_to_type=""
  command_to_type="$(cat "$SHARE_DIR/bootstrap-command")" || fail "The shared directory carries no bootstrap command"
  utm_guest_open_terminal "$ST_TEST_ID" "$PROVISION_SETTLE_SECONDS" || fail "The guest Terminal could not be opened through UTM's input commands"
  utm_guest_open_full_disk_access "$ST_TEST_ID" "$PROVISION_SETTLE_SECONDS" || fail "The fixed Full Disk Access command could not be typed into the guest"
  utm_monitor_say "$UTM_GUEST_FULL_DISK_ACCESS_MESSAGE"
  if ! utm_confirm "$UTM_GUEST_FULL_DISK_ACCESS_PROMPT"; then
    utm_monitor_log_error "Full Disk Access for the guest's Terminal was not confirmed, so the fixed bootstrap was not typed and nothing connected to the guest; enable Terminal in the guest's Full Disk Access list, quit Terminal, reopen it, and start a new run"
    exit 1
  fi
  utm_guest_open_terminal "$ST_TEST_ID" "$PROVISION_SETTLE_SECONDS" || fail "The guest Terminal could not be brought back through UTM's input commands after the Full Disk Access step, so the bootstrap was not typed"
  utm_guest_type_command "$ST_TEST_ID" "$command_to_type" "$PROVISION_SETTLE_SECONDS" || fail "The fixed guest bootstrap command could not be typed into the guest"
  utm_monitor_say "Bootstrap script running"
  wait_for_guest_endpoint || exit 1
  utm_monitor_log "The guest published its endpoint $UTM_GUEST_ADDRESS and its own host public key through $SHARE_DIR; both come from the guest itself, and UTM's address view of a bridged clone is never consulted"
  local known_hosts_dir=""
  known_hosts_dir="$(mktemp -d "$SHARE_ROOT/ssh.XXXXXX")" || fail "Could not create a private directory for the per-run known_hosts"
  chmod 700 "$known_hosts_dir" || exit 1
  MONITOR_KNOWN_HOSTS="$known_hosts_dir/known_hosts"
  utm_share_write_known_hosts "$known_hosts_dir" "$UTM_GUEST_ADDRESS" "$UTM_GUEST_KEY" || exit 1
  MONITOR_KEY="$SSH_KEY"
  MONITOR_TARGET="$GUEST_USER@$UTM_GUEST_ADDRESS"
  MONITOR_RUN_ID="$RUN_ID"
  MONITOR_PROBE="$(utm_monitor_probe_command "$guest_share" "/Users/$GUEST_USER/utm-test-runs/$RUN_ID" "$RUN_ID")" || exit 1
  local monitor_rc=0
  utm_monitor_wait || monitor_rc=$?
  case "$monitor_rc" in
  0) utm_monitor_say "Run $RUN_ID succeeded. The finish step returned zero in the guest." ;;
  1) utm_monitor_say "Run $RUN_ID failed in the guest. Inspect the virtual machine window and the host log." ;;
  3) utm_monitor_say "Run $RUN_ID timed out while still running in the guest." ;;
  esac
  utm_monitor_log "Host log for run $RUN_ID: $RUN_LOG"
  utm_monitor_log "Guest shared directory, host side: $SHARE_DIR"
  if [[ "$monitor_rc" -eq 0 && "$KEEP_SHARE" != "true" ]]; then
    utm_share_cleanup "$SHARE_ROOT" "$SHARE_DIR" || true
    utm_share_cleanup "$SHARE_ROOT" "$known_hosts_dir" || true
  else
    utm_monitor_log "Kept the per-run directories for diagnosis; remove them with '$(basename "$0") cleanup --share-dir <path>'"
  fi
  return "$monitor_rc"
}

cmd_status() {
  valid_identifier "$RUN_ID" || fail "Invalid run id '$RUN_ID': use 1-64 characters of A-Za-z0-9._-"
  local file="$RUN_LOG_DIR/$RUN_ID.log"
  if [[ ! -f "$file" ]]; then
    fail "No host log for run '$RUN_ID' in $RUN_LOG_DIR; this run was never started from this host"
  fi
  print_status "Status of run $RUN_ID (last 20 host log lines)"
  tail -n 20 -- "$file"
  return 0
}

cmd_cleanup() {
  utm_share_cleanup "$SHARE_ROOT" "$SHARE_DIR_IN" || exit 1
}

case "$COMMAND" in
run)
  cmd_run
  ;;
status)
  cmd_status
  ;;
cleanup)
  cmd_cleanup
  ;;
*)
  print_error "Unknown command: $COMMAND"
  echo "Use -h or --help for usage information"
  exit 2
  ;;
esac
