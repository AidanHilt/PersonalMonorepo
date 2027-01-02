#!/bin/bash
# The records the guest publishes into the per-run share: its bootstrap phase,
# and the one run-and-clone-bound endpoint record that carries the guest's own
# ssh-ed25519 host public key and the IPv4 address it answers on. Nothing here
# exits: callers decide what a failure means.
#include printing-and-output

SHARE_GUEST_ENDPOINT_FILE="guest-endpoint.out"
SHARE_GUEST_ENDPOINT_TMP="guest-endpoint.tmp"
SHARE_MAX_RECORD_BYTES="4096"

UTM_GUEST_ADDRESS="${UTM_GUEST_ADDRESS:-}"
UTM_GUEST_KEY="${UTM_GUEST_KEY:-}"

# 0 prints the guest bootstrap phase the guest publishes next to its logs, 1 no
# phase yet, 2 refused.
#shellcheck disable=SC2329
utm_endpoint_read_bootstrap_phase() {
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

# A dotted IPv4 address this host may pin in known_hosts: four decimal octets,
# and none of loopback, link-local, the unspecified address or a multicast or
# reserved range.
#shellcheck disable=SC2329
utm_endpoint_address_is_usable() {
  local address="$1" octet="" first=""
  local -a parts=()
  IFS='.' read -r -a parts <<<"$address"
  if [[ "${#parts[@]}" -ne 4 ]]; then
    return 1
  fi
  for octet in "${parts[@]}"; do
    if ! [[ "$octet" =~ ^[0-9]$|^[1-9][0-9]{0,2}$ ]]; then
      return 1
    fi
    if [[ "$octet" -gt 255 ]]; then
      return 1
    fi
  done
  first="${parts[0]}"
  case "$first" in
  0 | 127) return 1 ;;
  esac
  if [[ "$first" -ge 224 ]]; then
    return 1
  fi
  case "$address" in
  169.254.*) return 1 ;;
  esac
  return 0
}

# 0 sets UTM_GUEST_ADDRESS and UTM_GUEST_KEY from this run's endpoint record, 1
# nothing usable yet, 2 refused. Diagnostics go to stderr, so a caller may read
# the two values from the globals alone.
#shellcheck disable=SC2329
utm_endpoint_read_guest_endpoint() {
  local run_id="$1" clone_id="$2" dir="$3"
  local file="$dir/$SHARE_GUEST_ENDPOINT_FILE" size=""
  local marker_run="" marker_clone="" address_line="" address="" key_line="" extra=""
  local algo="" blob=""
  if [[ -L "$file" ]]; then
    print_error "The guest endpoint record $file is a symbolic link; refusing to read it" >&2
    return 2
  fi
  if [[ ! -e "$file" ]]; then
    return 1
  fi
  if [[ ! -f "$file" || ! -O "$file" ]]; then
    print_error "The guest endpoint record $file is not a regular file owned by the invoking user; refusing to read it" >&2
    return 2
  fi
  size="$(wc -c <"$file")" || return 2
  size="$(utm_trim "$size")"
  if ! [[ "$size" =~ ^[0-9]+$ ]] || [[ "$size" -gt "$SHARE_MAX_RECORD_BYTES" ]]; then
    print_error "The guest endpoint record $file is an implausible $size bytes; refusing to trust it" >&2
    return 2
  fi
  if [[ -e "$dir/$SHARE_GUEST_ENDPOINT_TMP" ]]; then
    print_status "The guest is still writing $SHARE_GUEST_ENDPOINT_TMP; waiting for its rename to complete" >&2
    return 1
  fi
  {
    IFS= read -r marker_run || true
    IFS= read -r marker_clone || true
    IFS= read -r address_line || true
    IFS= read -r key_line || true
    IFS= read -r extra || true
  } <"$file"
  if [[ "$marker_run" != "run_id=$run_id" || "$marker_clone" != "clone=$clone_id" ]]; then
    print_error "The guest endpoint record $file carries the marker '$marker_run / $marker_clone', not this run of $clone_id; refusing a stale record" >&2
    return 2
  fi
  if [[ -n "$extra" ]]; then
    print_error "The guest endpoint record $file carries more than the four lines this workflow writes; refusing to parse it" >&2
    return 2
  fi
  case "$address_line" in
  address=*) address="${address_line#address=}" ;;
  *)
    print_error "The guest endpoint record $file carries '$address_line' where an address=<ipv4> line is expected; refusing to pin an SSH endpoint from a record this workflow did not write" >&2
    return 2
    ;;
  esac
  if ! utm_endpoint_address_is_usable "$address"; then
    print_error "The guest published the address '$address', which is not a usable IPv4 address to pin (loopback, link-local, unspecified, multicast, reserved and malformed values are refused); refusing to build an SSH endpoint from it" >&2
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
  #shellcheck disable=SC2034
  UTM_GUEST_ADDRESS="$address"
  #shellcheck disable=SC2034
  UTM_GUEST_KEY="ssh-ed25519 $blob"
  return 0
}
