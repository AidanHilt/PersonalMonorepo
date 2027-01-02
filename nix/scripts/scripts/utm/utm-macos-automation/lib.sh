#!/bin/bash
# UTM's AppleScript dictionary, at the version (UTM 5.0.9 or newer) that carries
# image-less installation, registry-backed directory sharing and guest input.
# Each snippet's first line is the action tag its harness dispatches on.
#include printing-and-output

#shellcheck disable=SC2329
utm_automation_script() {
  case "$1" in
  host-info)
    cat <<'APPLESCRIPT'
-- utm-macos-test:host-info
return do shell script "uname -m; sysctl -n hw.physicalcpu; sw_vers -productName; sw_vers -productVersion"
APPLESCRIPT
    ;;
  utm-version)
    cat <<'APPLESCRIPT'
-- utm-macos-test:utm-version
tell application "UTM" to get version
APPLESCRIPT
    ;;
  list-vms)
    cat <<'APPLESCRIPT'
-- utm-macos-test:list-vms
set out to ""
tell application "UTM"
  repeat with vm in (every virtual machine)
    set out to out & (id of vm as text) & tab & (name of vm as text) & linefeed
  end repeat
end tell
return out
APPLESCRIPT
    ;;
  vm-status)
    cat <<'APPLESCRIPT'
-- utm-macos-test:vm-status
on run argv
  set targetId to item 1 of argv
  tell application "UTM"
    repeat with vm in (every virtual machine)
      if (id of vm as text) is targetId then return (status of vm as text)
    end repeat
  end tell
  error "no virtual machine with id " & targetId number 1728
end run
APPLESCRIPT
    ;;
  create-template-vm)
    cat <<'APPLESCRIPT'
-- utm-macos-test:create-template-vm
on run argv
  set vmName to item 1 of argv
  set memoryMiB to (item 2 of argv) as integer
  set cpuCount to (item 3 of argv) as integer
  set diskMiB to (item 4 of argv) as integer
  tell application "UTM"
    set vmConfiguration to {name:vmName, os:macOS, memory:memoryMiB, cpu cores:cpuCount, drives:{{guest size:diskMiB}}}
    set vm to (make new virtual machine with properties {backend:apple, configuration:vmConfiguration})
    return id of vm as text
  end tell
end run
APPLESCRIPT
    ;;
  install)
    cat <<'APPLESCRIPT'
-- utm-macos-test:install
on run argv
  set targetId to item 1 of argv
  tell application "UTM"
    install (first virtual machine whose id is targetId)
  end tell
end run
APPLESCRIPT
    ;;
  install-state)
    cat <<'APPLESCRIPT'
-- utm-macos-test:install-state
on run argv
  set targetId to item 1 of argv
  tell application "UTM"
    set installState to (query install (first virtual machine whose id is targetId))
    set installingText to (installing of installState) as text
    set progressText to (progress of installState) as text
    return installingText & tab & progressText
  end tell
end run
APPLESCRIPT
    ;;
  duplicate)
    cat <<'APPLESCRIPT'
-- utm-macos-test:duplicate
on run argv
  set sourceId to item 1 of argv
  set newName to item 2 of argv
  tell application "UTM"
    duplicate (first virtual machine whose id is sourceId) with properties {configuration:{name:newName}}
  end tell
end run
APPLESCRIPT
    ;;
  set-share)
    cat <<'APPLESCRIPT'
-- utm-macos-test:set-share
on run argv
  set targetId to item 1 of argv
  set sharePath to item 2 of argv
  tell application "UTM"
    set vm to (first virtual machine whose id is targetId)
    update registry vm with {(POSIX file sharePath)}
  end tell
end run
APPLESCRIPT
    ;;
  query-share)
    cat <<'APPLESCRIPT'
-- utm-macos-test:query-share
on run argv
  set targetId to item 1 of argv
  tell application "UTM"
    set vm to (first virtual machine whose id is targetId)
    set shareList to registry of vm
  end tell
  set out to ""
  repeat with shareEntry in shareList
    set out to out & (POSIX path of (shareEntry as text)) & linefeed
  end repeat
  return out
end run
APPLESCRIPT
    ;;
  show-window)
    cat <<'APPLESCRIPT'
-- utm-macos-test:show-window
on run argv
  set targetId to item 1 of argv
  tell application "UTM"
    set vm to (first virtual machine whose id is targetId)
    if (status of vm as text) is not "started" then error "virtual machine " & targetId & " is not started, so it has no display to show" number 1731
    activate
  end tell
end run
APPLESCRIPT
    ;;
  input-keystroke)
    cat <<'APPLESCRIPT'
-- utm-macos-test:input-keystroke
on run argv
  set targetId to item 1 of argv
  set typedText to item 2 of argv
  tell application "UTM"
    set vm to (first virtual machine whose id is targetId)
    input keystroke of vm text typedText
  end tell
end run
APPLESCRIPT
    ;;
  input-command-space)
    cat <<'APPLESCRIPT'
-- utm-macos-test:input-command-space
on run argv
  if (count of argv) is not 1 then error "input-command-space takes a virtual machine id and nothing else" number 1732
  set targetId to item 1 of argv
  tell application "UTM"
    set vm to (first virtual machine whose id is targetId)
    input keystroke of vm text " " with modifiers {command}
  end tell
end run
APPLESCRIPT
    ;;
  input-scan-code)
    cat <<'APPLESCRIPT'
-- utm-macos-test:input-scan-code
on run argv
  set targetId to item 1 of argv
  set codeList to {}
  repeat with codeIndex from 2 to (count of argv)
    set end of codeList to (item codeIndex of argv) as integer
  end repeat
  tell application "UTM"
    set vm to (first virtual machine whose id is targetId)
    input scan code of vm codes codeList
  end tell
end run
APPLESCRIPT
    ;;
  start)
    cat <<'APPLESCRIPT'
-- utm-macos-test:start
on run argv
  set targetId to item 1 of argv
  tell application "UTM"
    start (first virtual machine whose id is targetId)
  end tell
end run
APPLESCRIPT
    ;;
  query-ip)
    cat <<'APPLESCRIPT'
-- utm-macos-test:query-ip
on run argv
  set targetId to item 1 of argv
  tell application "UTM"
    set addressList to (query ip (first virtual machine whose id is targetId))
  end tell
  set out to ""
  repeat with address in addressList
    set out to out & (address as text) & linefeed
  end repeat
  return out
end run
APPLESCRIPT
    ;;
  query-network)
    cat <<'APPLESCRIPT'
-- utm-macos-test:query-network
on run argv
  set targetId to item 1 of argv
  tell application "UTM"
    set cfg to configuration of (first virtual machine whose id is targetId)
    set nets to (network interfaces of cfg)
    set out to ""
    repeat with nic in nets
      set nicMode to (mode of nic as text)
      set nicHost to ""
      try
        set nicHost to (host interface of nic as text)
      end try
      set out to out & nicMode & tab & nicHost & linefeed
    end repeat
    return out
  end tell
end run
APPLESCRIPT
    ;;
  set-bridge)
    cat <<'APPLESCRIPT'
-- utm-macos-test:set-bridge
on run argv
  set targetId to item 1 of argv
  set ifaceName to item 2 of argv
  tell application "UTM"
    set vm to (first virtual machine whose id is targetId)
    set cfg to configuration of vm
    set nets to (network interfaces of cfg)
    if (count of nets) is not 1 then error "virtual machine " & targetId & " has " & ((count of nets) as text) & " network interfaces, and this workflow configures exactly one" number 1741
    set nic to item 1 of nets
    set mode of nic to bridged
    set host interface of nic to ifaceName
    set item 1 of network interfaces of cfg to nic
    update configuration of vm with cfg
  end tell
end run
APPLESCRIPT
    ;;
  stop)
    cat <<'APPLESCRIPT'
-- utm-macos-test:stop
on run argv
  set targetId to item 1 of argv
  tell application "UTM"
    stop (first virtual machine whose id is targetId)
  end tell
end run
APPLESCRIPT
    ;;
  delete)
    cat <<'APPLESCRIPT'
-- utm-macos-test:delete
on run argv
  set targetId to item 1 of argv
  tell application "UTM"
    delete (first virtual machine whose id is targetId)
  end tell
end run
APPLESCRIPT
    ;;
  *)
    print_error "Unknown UTM automation action: $1"
    return 1
    ;;
  esac
}

#shellcheck disable=SC2329
utm_host_facts() {
  utm_automation host-info || return 1
  # do shell script joins the output of the commands it runs with CR.
  local reply="${UTM_REPLY//$'\r\n'/$'\n'}"
  reply="${reply//$'\r'/$'\n'}"
  local line
  local -a lines=()
  while IFS= read -r line; do
    lines+=("$line")
  done <<<"$reply"
  if [[ "${#lines[@]}" -ne 4 ]]; then
    print_error "UTM reported ${#lines[@]} host facts where four are expected (architecture, physical CPU count, product name, product version); nothing was changed"
    return 1
  fi
  #shellcheck disable=SC2034
  UTM_HOST_ARCH="${lines[0]}"
  #shellcheck disable=SC2034
  UTM_HOST_CPUS="${lines[1]}"
  #shellcheck disable=SC2034
  UTM_HOST_PRODUCT="${lines[2]}"
  #shellcheck disable=SC2034
  UTM_HOST_VERSION="${lines[3]}"
  return 0
}

#shellcheck disable=SC2329
utm_automation() {
  local action="$1"
  shift
  local script
  if ! script="$(utm_automation_script "$action")"; then
    return 1
  fi
  if ! UTM_REPLY="$("${UTM_OSASCRIPT:-osascript}" -e "$script" "$@" 2>&1)"; then
    print_error "UTM automation ($action) failed: $UTM_REPLY"
    return 1
  fi
  return 0
}
