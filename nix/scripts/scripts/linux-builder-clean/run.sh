#!/bin/bash

#include printing-and-output
#include args-and-help

set -euo pipefail

# linux-builder on nix-darwin is a persistent QEMU VM (`ephemeral = false`),
# so its disk image is never recreated on its own and the Nix store inside it
# grows until the image fills the disk. This script is the maintenance half of
# that trade-off: by default it garbage-collects inside the running VM, and
# with --reset it throws the VM away so it comes back with a fresh image.
#
# The mechanics below are what nix-darwin actually installs on macOS, verified
# against nix-darwin d31953cf55f9027a56e9be938daf5db8c5655663
# (modules/nix/linux-builder.nix):
#
#   - a SYSTEM launchd daemon, label org.nixos.linux-builder, whose plist is
#     $BUILDER_PLIST (KeepAlive = true, RunAtLoad = true, and
#     WorkingDirectory = /var/lib/linux-builder);
#   - ssh access through /etc/ssh/ssh_config.d/100-linux-builder.conf, i.e.
#     plain `ssh linux-builder` (user builder, port 31022), authenticating
#     with /etc/nix/builder_ed25519 -- installed root-only, which is why this
#     script needs root and why the scheduled run is a system daemon;
#   - inside the VM the builder user is a normal, non-sudo user that IS in
#     nix.settings.trusted-users, so in-VM garbage collection needs no sudo;
#   - because KeepAlive = true, a booted-out or crashed daemon relaunches
#     immediately and recreates the VM image from scratch on its own.

readonly BUILDER_LABEL="org.nixos.linux-builder"
readonly BUILDER_PLIST="/Library/LaunchDaemons/${BUILDER_LABEL}.plist"
readonly BUILDER_DISK="/var/lib/linux-builder/nixos.qcow2"
readonly BUILDER_SSH_TARGET="linux-builder"
# BatchMode turns a missing host key or a password prompt into a fast, loud
# failure instead of a hung scheduled job (the daemon has no tty);
# ConnectTimeout bounds a VM that is not answering at all.
readonly SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)
# A relaunched VM still has to boot and start sshd, so give it ~5 minutes
# before warning (the timer should not block forever on a VM that may simply
# have failed to boot).
readonly SSH_WAIT_ATTEMPTS=30
readonly SSH_WAIT_SECONDS=5
# bootout is asynchronous: give the daemon a few seconds to actually leave the
# system domain before its disk image is unlinked out from under QEMU.
readonly STOP_WAIT_SECONDS=30

KEEP_DAYS=""
RESET=false
DRY_RUN=false

args_description "Garbage-collect the nix-darwin linux-builder VM, or reset it to a fresh disk image."
args_example "sudo $(basename "$0")"
args_example "sudo $(basename "$0") --keep 7"
args_example "sudo $(basename "$0") --reset --dry-run"
args_value "-k" "--keep" KEEP_DAYS "DAYS" "Inside the VM, only delete store generations older than DAYS (default: all of them, i.e. nix-collect-garbage -d)"
args_flag "" "--reset" RESET "Stop the builder, delete its disk image, then start it again (destroys everything inside the VM)"
args_flag "" "--dry-run" DRY_RUN "Print what would run instead of running it"

args_parse "$@" || {
  rc=$?
  exit "$(args_rc "$rc")"
}

readonly KEEP_DAYS RESET DRY_RUN

if [[ "$RESET" == true && -n "$KEEP_DAYS" ]]; then
  print_error "--reset and --keep are mutually exclusive: --reset throws the VM's whole store away"
  exit 2
fi

if [[ -n "$KEEP_DAYS" && ! "$KEEP_DAYS" =~ ^[0-9]+$ ]]; then
  print_error "--keep expects a whole number of days, got: $KEEP_DAYS"
  exit 2
fi

# Nothing is installed for us on a machine without linux-builder (e.g. a
# work-flavor host, which never imports personal.nix), so exit quietly rather
# than failing a timer that is harmless there.
if [[ ! -e "$BUILDER_PLIST" ]]; then
  print_status "linux-builder is not installed on this machine (${BUILDER_PLIST} is missing); nothing to do"
  exit 0
fi

# Both modes read /etc/nix/builder_ed25519 through ssh, and --reset also drives
# launchctl's system domain and deletes a root-owned file. --dry-run only
# prints commands, so it stays usable unprivileged.
require_root() {
  if [[ "$DRY_RUN" == true ]]; then
    print_debug "skipping the root check under --dry-run"
    return 0
  fi

  local current_uid
  current_uid="$(id -u)"
  if [[ "$current_uid" -ne 0 ]]; then
    print_error "Linux-builder-clean must run as root: the builder ssh key (/etc/nix/builder_ed25519) is root-only"
    print_error "Re-run it with sudo, e.g. sudo $(basename "$0")"
    return 1
  fi
}

if ! require_root; then
  exit 1
fi

# Under --dry-run this echoes the command instead of running it, so the printed
# line is exactly what a real run would execute.
run_cmd() {
  if [[ "$DRY_RUN" == true ]]; then
    print_status "[dry-run] $*"
    return 0
  fi
  print_debug "running: $*"
  "$@"
}

builder_ssh() {
  ssh "${SSH_OPTS[@]}" "$BUILDER_SSH_TARGET" -- "$@"
}

# --delete-older-than takes a duration suffix and KEEP_DAYS is already
# validated as bare digits; with no --keep, -d deletes every old generation.
builder_gc_args() {
  if [[ -n "$KEEP_DAYS" ]]; then
    printf '%s\n' "--delete-older-than" "${KEEP_DAYS}d"
    return 0
  fi
  printf '%s\n' "-d"
}

collect_garbage() {
  local -a gc_args=()
  local arg

  while IFS= read -r arg; do
    gc_args+=("$arg")
  done < <(builder_gc_args)

  print_status "Collecting garbage inside the linux-builder VM"
  if ! run_cmd builder_ssh nix-collect-garbage "${gc_args[@]}"; then
    print_error "In-VM garbage collection failed; see the output above"
    return 1
  fi
  print_status "linux-builder garbage collection finished"
}

wait_for_builder_stop() {
  local waited=0
  while launchctl print "system/${BUILDER_LABEL}" >/dev/null 2>&1; do
    if [[ "$waited" -ge "$STOP_WAIT_SECONDS" ]]; then
      print_warning "linux-builder is still registered with launchd after ${STOP_WAIT_SECONDS}s; continuing anyway"
      return 0
    fi
    sleep 1
    waited=$((waited + 1))
  done
  return 0
}

wait_for_builder_ssh() {
  local attempt
  for ((attempt = 1; attempt <= SSH_WAIT_ATTEMPTS; attempt += 1)); do
    if builder_ssh true >/dev/null 2>&1; then
      return 0
    fi
    print_debug "linux-builder has not answered ssh yet (attempt ${attempt}/${SSH_WAIT_ATTEMPTS})"
    sleep "$SSH_WAIT_SECONDS"
  done
  return 1
}

reset_builder() {
  local reclaimed=""

  if [[ -e "$BUILDER_DISK" ]]; then
    reclaimed="$(du -h "$BUILDER_DISK" | cut -f 1)"
    print_warning "About to stop linux-builder and delete ${BUILDER_DISK} (${reclaimed}); anything not rebuilt afterwards is gone"
  else
    print_status "${BUILDER_DISK} does not exist; only the builder daemon needs restarting"
  fi

  # A failed bootout just means the daemon was never bootstrapped or is already
  # gone, which is exactly the state we are trying to reach.
  if ! run_cmd launchctl bootout "system/${BUILDER_LABEL}"; then
    print_warning "launchctl bootout reported a failure; assuming the builder is already stopped"
  fi

  if [[ "$DRY_RUN" == false ]]; then
    wait_for_builder_stop
  fi

  if [[ -e "$BUILDER_DISK" ]]; then
    run_cmd rm -f "$BUILDER_DISK"
    print_status "Deleted ${BUILDER_DISK} (reclaimed ${reclaimed}); the daemon recreates the VM on next use"
  fi

  # KeepAlive = true means bootstrapping relaunches the builder right away, and
  # the relaunched daemon creates a fresh image rather than reusing one.
  if ! run_cmd launchctl bootstrap system "$BUILDER_PLIST"; then
    print_error "Failed to bootstrap ${BUILDER_LABEL} from ${BUILDER_PLIST}"
    return 1
  fi
  print_status "Restarted ${BUILDER_LABEL}"

  if [[ "$DRY_RUN" == true ]]; then
    print_status "[dry-run] not waiting for the fresh VM to answer ssh"
    return 0
  fi

  print_status "Waiting for the fresh VM to answer ssh"
  if wait_for_builder_ssh; then
    print_status "linux-builder is back up"
  else
    print_warning "linux-builder did not answer ssh within $((SSH_WAIT_ATTEMPTS * SSH_WAIT_SECONDS))s; it will be recreated on the next build"
  fi
}

if [[ "$RESET" == true ]]; then
  reset_builder
else
  collect_garbage
fi
