#!/bin/bash
# Driving a fresh clone's first boot: UTM's provisioning start, the fixed guest
# bootstrap on the per-run share, and the keystrokes that run it in the guest's
# GUI Terminal. Nothing here exits: callers decide what a failure means.
#include utm-macos-automation
#include utm-macos-test-support
#include printing-and-output

UTMCTL="${UTM_MACOS_UTMCTL:-/Applications/UTM.app/Contents/MacOS/utmctl}"
GUEST_USER="${UTM_MACOS_GUEST_USER:-test}"
UTM_GUEST_PASSWORD="${UTM_GUEST_PASSWORD:-}"
UTM_SCAN_CODE_RETURN="28"
UTM_SCAN_CODE_RETURN_RELEASE="156"
GUEST_KEY_HYPERION="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIImw5CsGmsR1WTunv5bvNcozmoUSgJf76RMvy6SZtA2R aidan@hyperion"
GUEST_KEY_BIG_BOI="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICWRZws+JjItD7G/MgDqvcj6OCLzizV87AcYJvxEHXys aidan@big-boi-desktop"
GUEST_MAX_KEY_BYTES="65536"

#shellcheck disable=SC2329
utm_guest_authorized_keys() {
  printf '%s\n%s\n' "$GUEST_KEY_HYPERION" "$GUEST_KEY_BIG_BOI"
}

# 0 the key can be shown to be one the guest authorizes, 1 it cannot be checked,
# 2 refused.
#shellcheck disable=SC2329
utm_guest_verify_key() {
  local key="$1" first="" pub="" line="" size="" pk_mid='PRIVATE' pk_last='KEY' pk_dashes='-----'
  if [[ -L "$key" ]]; then
    print_error "The ssh key '$key' is a symbolic link; refusing to offer it to the guest, and nothing was started"
    return 2
  fi
  if [[ ! -f "$key" || ! -r "$key" ]]; then
    print_error "The ssh key '$key' is not a readable regular file; nothing was started"
    return 2
  fi
  if [[ ! -O "$key" ]]; then
    print_error "The ssh key '$key' is not owned by the invoking user; refusing to offer it to the guest, and nothing was started"
    return 2
  fi
  size="$(wc -c <"$key")" || return 2
  size="$(utm_trim "$size")"
  if ! [[ "$size" =~ ^[0-9]+$ ]] || [[ "$size" -gt "$GUEST_MAX_KEY_BYTES" ]]; then
    print_error "The ssh key '$key' is an implausible $size bytes; refusing to offer it to the guest"
    return 2
  fi
  IFS= read -r first <"$key" || true
  case "$first" in
  "-----BEGIN OPENSSH $pk_mid $pk_last$pk_dashes" | "-----BEGIN RSA $pk_mid $pk_last$pk_dashes" | "-----BEGIN EC $pk_mid $pk_last$pk_dashes") ;;
  *)
    print_error "The ssh key '$key' does not start with a private-key header (it starts with '$first'); refusing to offer it to the guest"
    return 2
    ;;
  esac
  pub="$key.pub"
  if [[ -L "$pub" || (-e "$pub" && ! -f "$pub") ]]; then
    print_error "The public key '$pub' is a symbolic link or not a regular file; refusing to rely on it"
    return 2
  fi
  if [[ ! -f "$pub" ]]; then
    print_warning "The key '$key' has no '$pub' beside it, so this workflow cannot confirm the guest authorizes it; SSH authentication needs the matching public key in the guest's authorized_keys, and a mismatch only shows up as a failed connection"
    return 1
  fi
  line="$(head -n 1 -- "$pub")" || return 2
  case "$line" in
  "$GUEST_KEY_HYPERION" | "$GUEST_KEY_BIG_BOI") return 0 ;;
  esac
  print_error "The public half '$pub' is not one of the two keys the guest authorizes (aidan@hyperion, aidan@big-boi-desktop), so SSH can only fail; pass a key that matches or authorize this one in the guest. Nothing was started"
  return 2
}

#shellcheck disable=SC2329
utm_guest_bootstrap_script() {
  cat <<'GUEST'
#!/bin/bash
# Fixed guest bootstrap for one UTM macOS test run. Every parameter comes from
# a file in the directory this script lives in, so nothing is typed on a
# command line and no secret is present here.
set -u
share="$(cd -- "$(dirname -- "$0")" && pwd -P)" || exit 1
log="$share/bootstrap.log"
phase() {
  printf '%s\n' "$1" >"$share/bootstrap.phase.tmp" && mv -f "$share/bootstrap.phase.tmp" "$share/bootstrap.phase"
}
say_log() {
  printf '%s\n' "$1" >>"$log"
}
for name in run-id branch flake-dir authorized-keys.pub; do
  if [ ! -f "$share/$name" ]; then
    phase "failed-missing-$name"
    say_log "missing $name in the shared directory"
    exit 1
  fi
done
run_id="$(cat "$share/run-id")" || exit 1
branch="$(cat "$share/branch")" || exit 1
flake_dir="$(cat "$share/flake-dir")" || exit 1
phase keys-installing
mkdir -p "$HOME/.ssh" || { phase failed-ssh-dir; exit 1; }
chmod 700 "$HOME/.ssh" || { phase failed-ssh-dir; exit 1; }
touch "$HOME/.ssh/authorized_keys" || { phase failed-authorized-keys; exit 1; }
chmod 600 "$HOME/.ssh/authorized_keys" || { phase failed-authorized-keys; exit 1; }
added=0
while IFS= read -r key; do
  case "$key" in
  '') continue ;;
  ssh-ed25519\ AAAA*) ;;
  *)
    phase failed-malformed-key
    say_log "the key list carries an entry that is not an ssh-ed25519 public key"
    exit 1
    ;;
  esac
  if ! grep -qxF -- "$key" "$HOME/.ssh/authorized_keys"; then
    printf '%s\n' "$key" >>"$HOME/.ssh/authorized_keys" || { phase failed-authorized-keys; exit 1; }
    added=$((added + 1))
  fi
done <"$share/authorized-keys.pub"
say_log "authorized_keys: added $added key(s); existing entries untouched"
sshd_trigger_port=22
sshd_trigger_checks=60
sshd_trigger_seconds=1
sshd_trigger_check=0
phase sshd-triggering
while :; do
  if (exec 3<>"/dev/tcp/127.0.0.1/$sshd_trigger_port") 2>/dev/null; then
    break
  fi
  if [ "$sshd_trigger_check" -ge "$sshd_trigger_checks" ]; then
    phase failed-sshd-trigger
    say_log "no TCP connection to 127.0.0.1:$sshd_trigger_port after $sshd_trigger_checks attempt(s) over $sshd_trigger_seconds second(s) each; Remote Login is not listening, so its sshd has no reason to create a host key"
    exit 1
  fi
  sshd_trigger_check=$((sshd_trigger_check + 1))
  sleep "$sshd_trigger_seconds"
done

# The address to publish is the one this guest's own default route leaves by;
# nothing here reads UTM's view of the guest's address.
default_route_interface() {
  local output="" line=""
  output="$(route -n get default 2>/dev/null)" || return 1
  while IFS= read -r line; do
    case "$line" in
    *"interface: "*)
      printf '%s' "${line##*interface: }"
      return 0
      ;;
    esac
  done <<<"$output"
  return 1
}

guest_ipv4() {
  local iface="" output="" line=""
  iface="$(default_route_interface)" || return 1
  case "$iface" in
  '' | *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  output="$(ifconfig "$iface" 2>/dev/null)" || return 1
  set -f
  while IFS= read -r line; do
    set -- $line
    if [ "${1:-}" = "inet" ] && [ -n "${2:-}" ]; then
      printf '%s' "${2}"
      return 0
    fi
  done <<<"$output"
  return 1
}

ipv4_usable() {
  local addr="$1" octet="" count=0 first=""
  local IFS=.
  set -f
  for octet in $addr; do
    count=$((count + 1))
    case "$octet" in
    '' | *[!0-9]*) return 1 ;;
    esac
    if [ "${#octet}" -gt 3 ] || [ "$octet" -gt 255 ]; then
      return 1
    fi
  done
  if [ "$count" -ne 4 ]; then
    return 1
  fi
  first="${addr%%.*}"
  case "$first" in
  0 | 127) return 1 ;;
  esac
  if [ "$first" -ge 224 ]; then
    return 1
  fi
  case "$addr" in
  169.254.*) return 1 ;;
  esac
  return 0
}

host_key="/etc/ssh/ssh_host_ed25519_key.pub"
endpoint_checks=60
endpoint_check_seconds=1
endpoint_check=0
host_line=""
address=""
phase endpoint-waiting
while :; do
  if [ -z "$host_line" ] && [ -f "$host_key" ] && [ -r "$host_key" ]; then
    key_candidate="$(head -n 1 "$host_key" 2>/dev/null)"
    case "$key_candidate" in
    ssh-ed25519\ AAAA*) host_line="$key_candidate" ;;
    '') ;;
    *)
      phase failed-host-key-algorithm
      say_log "the guest host public key is not ssh-ed25519"
      exit 1
      ;;
    esac
  fi
  if [ -z "$address" ]; then
    address_candidate="$(guest_ipv4)" || address_candidate=""
    if [ -n "$address_candidate" ] && ipv4_usable "$address_candidate"; then
      address="$address_candidate"
    fi
  fi
  if [ -n "$host_line" ] && [ -n "$address" ]; then
    break
  fi
  if [ "$endpoint_check" -ge "$endpoint_checks" ]; then
    break
  fi
  endpoint_check=$((endpoint_check + 1))
  sleep "$endpoint_check_seconds"
done
if [ -z "$host_line" ]; then
  phase failed-no-host-key
  say_log "no readable $host_key after $endpoint_checks check(s) over $endpoint_check_seconds second(s) each; Remote Login did not create an Ed25519 host key"
  exit 1
fi
if [ -z "$address" ]; then
  phase failed-no-guest-address
  say_log "no usable IPv4 address on the guest's default-route interface after $endpoint_checks check(s) over $endpoint_check_seconds second(s) each, so the host has no address to pin; UTM's own address view is never used instead"
  exit 1
fi
# guest-endpoint.tmp and guest-endpoint.out are the names the host reads.
{
  cat "$share/run-marker" || exit 1
  printf 'address=%s\n' "$address"
  printf '%s\n' "$host_line"
} >"$share/guest-endpoint.tmp" || { phase failed-endpoint-write; exit 1; }
mv -f "$share/guest-endpoint.tmp" "$share/guest-endpoint.out" || { phase failed-endpoint-write; exit 1; }
phase installer-fetching
if ! curl -fsSL "https://raw.githubusercontent.com/AidanHilt/PersonalMonorepo/$branch/$flake_dir/darwin-install.sh" >"$share/darwin-install.sh"; then
  phase failed-installer-fetch
  say_log "could not fetch darwin-install.sh for branch $branch"
  exit 1
fi
phase installer-running
say_log "running the installer for branch $branch in $flake_dir as run $run_id"
DARWIN_INSTALL_UTM_RUN_ID="$run_id" bash "$share/darwin-install.sh" "$branch" "$flake_dir" 2>&1 | tee -a "$log"
installer_status="${PIPESTATUS[0]}"
if [ "$installer_status" -eq 0 ]; then
  phase installer-succeeded
else
  phase "installer-failed exit=$installer_status"
fi
exit "$installer_status"
GUEST
}

#shellcheck disable=SC2329
utm_guest_share_payload() {
  local dir="$1" guest_bootstrap="$2" command_to_type=""
  if [[ -z "$dir" || ! -d "$dir" ]]; then
    print_error "No shared directory to populate; nothing was provisioned"
    return 1
  fi
  command_to_type="$(utm_guest_share_command "$guest_bootstrap")" || return 1
  utm_guest_authorized_keys >"$dir/authorized-keys.pub" || return 1
  printf '%s\n' "$command_to_type" >"$dir/bootstrap-command" || return 1
  utm_guest_bootstrap_script >"$dir/bootstrap.sh" || return 1
  chmod 644 "$dir/authorized-keys.pub" "$dir/bootstrap-command" || return 1
  chmod 755 "$dir/bootstrap.sh" || return 1
  print_status "Wrote the fixed guest bootstrap and the two public SSH keys into $dir"
  return 0
}

#shellcheck disable=SC2329
utm_guest_read_password() {
  local password=""
  set +x
  if ! IFS= read -r -s -p "Password for the guest user '$GUEST_USER' (read once, never logged): " password; then
    printf '\n' >&2
    print_error "No guest password could be read; nothing was provisioned and no second attempt is made"
    return 1
  fi
  printf '\n' >&2
  if [[ -z "$password" ]]; then
    print_error "The guest password is empty; nothing was provisioned"
    return 1
  fi
  UTM_GUEST_PASSWORD="$password"
  return 0
}

#shellcheck disable=SC2329
utm_guest_provision() {
  local vm_id="$1" status=""
  if ! utm_require_utm_version 5 0 9 "first-boot provisioning through utmctl"; then
    return 1
  fi
  if [[ ! -x "$UTMCTL" ]]; then
    print_error "utmctl is not executable at $UTMCTL; install UTM 5.0.9 or newer, or point UTM_MACOS_UTMCTL at it. Nothing was provisioned"
    return 1
  fi
  utm_guest_read_password || return 1
  print_status "Starting $(utm_describe_vm "$vm_id") with first-boot provisioning for user '$GUEST_USER' (auto-login and Remote Login)"
  set +x
  if ! printf '%s\n' "$UTM_GUEST_PASSWORD" | "$UTMCTL" start "$vm_id" \
    --provision-username "$GUEST_USER" \
    --provision-password-stdin \
    --provision-auto-login \
    --provision-ssh; then
    UTM_GUEST_PASSWORD=""
    print_error "utmctl could not start $(utm_describe_vm "$vm_id") with provisioning. First-boot provisioning is never retried automatically: the clone is now unprovisioned, so delete it with 'destroy' or 'recreate' and start a fresh clone. UTM's provisioning needs a macOS 27 or newer guest image"
    return 1
  fi
  UTM_GUEST_PASSWORD=""
  status="$(utm_vm_status "$vm_id")" || return 1
  if [[ "$status" != "started" ]]; then
    print_error "UTM reports $(utm_describe_vm "$vm_id") as '$status' after provisioning; nothing else was attempted"
    return 1
  fi
  print_status "Provisioned and started $(utm_describe_vm "$vm_id"); its password is unchanged, so type it at any sudo prompt inside the guest window"
  return 0
}

#shellcheck disable=SC2329
utm_guest_open_terminal() {
  local vm_id="$1" settle="$2"
  print_status "Opening the display window of $(utm_describe_vm "$vm_id") and launching Terminal in the guest"
  utm_automation show-window "$vm_id" || return 1
  sleep "$settle"
  utm_automation input-command-space "$vm_id" || return 1
  sleep "$settle"
  utm_automation input-keystroke "$vm_id" "Terminal" || return 1
  sleep "$settle"
  utm_guest_press_return "$vm_id" || return 1
  sleep "$settle"
  return 0
}

# A fresh clone's Terminal is denied the paths the installer and Home Manager
# activation need until a human grants it Full Disk Access in the guest.
UTM_GUEST_FULL_DISK_ACCESS_PANE="x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
#shellcheck disable=SC2034
UTM_GUEST_FULL_DISK_ACCESS_MESSAGE="Enable Terminal Full Disk Access"
#shellcheck disable=SC2034
UTM_GUEST_FULL_DISK_ACCESS_PROMPT="Enabled and reopened?"

#shellcheck disable=SC2329
utm_guest_open_full_disk_access() {
  local vm_id="$1" settle="$2"
  print_status "Asking the guest to open System Settings at Full Disk Access; UTM accepting the keystroke does not open the pane and grants nothing"
  utm_guest_type_line "$vm_id" "open '$UTM_GUEST_FULL_DISK_ACCESS_PANE'" "$settle" || return 1
  return 0
}

#shellcheck disable=SC2329
utm_guest_type_line() {
  local vm_id="$1" text="$2" settle="$3"
  utm_automation input-keystroke "$vm_id" "$text" || return 1
  sleep "$settle"
  utm_guest_press_return "$vm_id" || return 1
  return 0
}

# Return arrives as a set-1 make code and its break code in one call, so a
# failed run never leaves the key held down.
#shellcheck disable=SC2329
utm_guest_press_return() {
  utm_automation input-scan-code "$1" "$UTM_SCAN_CODE_RETURN" "$UTM_SCAN_CODE_RETURN_RELEASE"
}

# 0 prints the exact command typed into the guest Terminal, 1 refuses the path.
#shellcheck disable=SC2329
utm_guest_share_command() {
  local guest_path="$1"
  case "$guest_path" in
  *$'\n'* | *$'\t'*)
    print_error "The guest path '$guest_path' carries a control character; refusing to type it into a guest"
    return 1
    ;;
  esac
  if [[ "$guest_path" != /* || ! "$guest_path" =~ ^/[A-Za-z0-9._/[:space:]-]+$ ]]; then
    print_error "The guest path '$guest_path' cannot be typed into a guest Terminal safely; point --guest-share at the mounted share and use a path of plain ASCII characters, spaces allowed"
    return 1
  fi
  if [[ "$guest_path" != */bootstrap.sh ]]; then
    print_error "The guest bootstrap path '$guest_path' does not end in bootstrap.sh; refusing"
    return 1
  fi
  printf "bash '%s'" "$guest_path"
  return 0
}

#shellcheck disable=SC2329
utm_guest_type_command() {
  local vm_id="$1" command_to_type="$2" settle="$3"
  case "$command_to_type" in
  "bash '/"*"/bootstrap.sh'") ;;
  *)
    print_error "The guest command '$command_to_type' is not the fixed bootstrap invocation this workflow types; refusing"
    return 1
    ;;
  esac
  utm_guest_type_line "$vm_id" "$command_to_type" "$settle" || return 1
  return 0
}
