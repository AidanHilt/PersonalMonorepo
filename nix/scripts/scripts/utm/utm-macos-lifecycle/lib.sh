#!/bin/bash
# Starting a managed UTM guest, reading back the IP address UTM reports for it,
# and reaching its sshd's TCP socket, for the orchestration that runs a test
# inside the guest.
#include utm-macos-automation
#include utm-macos-test-support
#include printing-and-output

UTM_REPLY="${UTM_REPLY:-}"

#shellcheck disable=SC2329
utm_vm_start() {
  local id="$1" label="$2" seconds="$3" attempts="$4" attempt=0 status=""
  if status="$(utm_vm_status "$id")" && [[ "$status" == "started" ]]; then
    print_status "$label $(utm_describe_vm "$id") is already started"
    return 0
  fi
  print_status "Starting $label $(utm_describe_vm "$id")"
  utm_automation start "$id" || return 1
  while [[ "$attempt" -lt "$attempts" ]]; do
    if status="$(utm_vm_status "$id")" && [[ "$status" == "started" ]]; then
      print_status "$label $(utm_describe_vm "$id") is started"
      return 0
    fi
    sleep "$seconds"
    attempt=$((attempt + 1))
  done
  print_error "$label $(utm_describe_vm "$id") did not reach 'started' (UTM reports '${status:-unknown}')"
  return 1
}

# 0 prints the address, 1 means none reported, 2 means the query failed.
#shellcheck disable=SC2329
utm_vm_query_ipv4() {
  local id="$1" line
  if ! utm_automation query-ip "$id" >&2; then
    return 2
  fi
  while IFS= read -r line; do
    line="$(utm_trim "$line")"
    if [[ "$line" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      printf '%s' "$line"
      return 0
    fi
  done <<<"$UTM_REPLY"
  return 1
}

# 0 the address accepted a TCP connection, 1 it did not, 2 the probe cannot run.
# Scan mode sends no data: this only asks a socket-activated sshd to create its
# host key, so nothing is authenticated, read as a banner or trusted.
#shellcheck disable=SC2329
utm_vm_tcp_probe() {
  local tool="$1" address="$2" port="$3" seconds="$4" output=""
  if [[ ! -x "$tool" ]]; then
    print_error "No TCP probe tool at '$tool', so the guest's sshd could not be asked for a host key; nothing was typed into the guest and no address, banner or key was read or trusted" >&2
    return 2
  fi
  case "$address" in
  '' | *[!0-9.]*)
    print_error "The guest address '$address' is not a dotted IPv4 address; refusing to probe it" >&2
    return 2
    ;;
  esac
  case "$port" in
  '' | *[!0-9]*)
    print_error "The port '$port' is not a port number; refusing to probe it" >&2
    return 2
    ;;
  esac
  if output="$("$tool" -z -w "$seconds" "$address" "$port" 2>&1)"; then
    return 0
  fi
  if [[ -n "$output" ]]; then
    print_status "The TCP probe of $address port $port reported: $output" >&2
  fi
  return 1
}

# 0 prints the address, 1 means none appeared in time, 2 means no query worked.
#shellcheck disable=SC2329
utm_vm_wait_ipv4() {
  local id="$1" label="$2" seconds="$3" attempts="$4" attempt=0 address="" rc=1
  while [[ "$attempt" -lt "$attempts" ]]; do
    if address="$(utm_vm_query_ipv4 "$id")"; then
      printf '%s' "$address"
      return 0
    else
      rc=$?
    fi
    print_status "Waiting for UTM to report an IPv4 address for $label $(utm_describe_vm "$id")" >&2
    sleep "$seconds"
    attempt=$((attempt + 1))
  done
  return "$rc"
}
