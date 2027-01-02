#!/bin/bash
# Monitoring one guest run over strictly verified SSH, and speaking the stages
# that need a human at the machine. Nothing here exits: callers decide what a
# failure means.
#include printing-and-output

MONITOR_LOG="${MONITOR_LOG:-}"
MONITOR_SSH="${MONITOR_SSH:-/usr/bin/ssh}"
MONITOR_SAY="${MONITOR_SAY:-/usr/bin/say}"
MONITOR_KNOWN_HOSTS="${MONITOR_KNOWN_HOSTS:-}"
MONITOR_KEY="${MONITOR_KEY:-}"
MONITOR_TARGET="${MONITOR_TARGET:-}"
MONITOR_PROBE="${MONITOR_PROBE:-}"
MONITOR_RUN_ID="${MONITOR_RUN_ID:-}"
MONITOR_POLL_SECONDS="${MONITOR_POLL_SECONDS:-15}"
MONITOR_TIMEOUT_SECONDS="${MONITOR_TIMEOUT_SECONDS:-14400}"
MONITOR_DEADLINE="${MONITOR_DEADLINE:-0}"
MONITOR_SAY_VOICE="${MONITOR_SAY_VOICE:-}"
MONITOR_SAY_ENABLED="${MONITOR_SAY_ENABLED:-false}"
MONITOR_SSH_OPTIONS=()

#shellcheck disable=SC2329
utm_monitor_log() {
  print_status "$1"
  if [[ -n "$MONITOR_LOG" ]]; then
    printf '%s\n' "$1" >>"$MONITOR_LOG"
  fi
  return 0
}

#shellcheck disable=SC2329
utm_monitor_log_error() {
  print_error "$1"
  if [[ -n "$MONITOR_LOG" ]]; then
    printf 'ERROR %s\n' "$1" >>"$MONITOR_LOG"
  fi
  return 0
}

#shellcheck disable=SC2329
utm_monitor_log_open() {
  local file="$1" dir
  dir="$(dirname -- "$file")"
  mkdir -p -- "$dir" || return 1
  if [[ -L "$file" ]]; then
    print_error "The log file $file is a symbolic link; refusing to write it"
    return 1
  fi
  : >"$file" || return 1
  chmod 600 "$file" || return 1
  MONITOR_LOG="$file"
  return 0
}

#shellcheck disable=SC2329
utm_monitor_say_init() {
  local wanted="$1" listing=""
  MONITOR_SAY_ENABLED="false"
  MONITOR_SAY_VOICE=""
  if [[ "$wanted" != "true" ]]; then
    return 0
  fi
  if [[ ! -x "$MONITOR_SAY" ]]; then
    print_warning "No speech output at $MONITOR_SAY; actionable stages are printed as text only"
    return 0
  fi
  listing="$("$MONITOR_SAY" -v '?' 2>/dev/null)" || listing=""
  if [[ "$listing" == *Daniel* ]]; then
    MONITOR_SAY_VOICE="Daniel"
  fi
  MONITOR_SAY_ENABLED="true"
  return 0
}

#shellcheck disable=SC2329
utm_monitor_say() {
  local message="$1"
  utm_monitor_log "$message"
  [[ "$MONITOR_SAY_ENABLED" == "true" ]] || return 0
  if [[ -n "$MONITOR_SAY_VOICE" ]]; then
    "$MONITOR_SAY" -v "$MONITOR_SAY_VOICE" "$message" >/dev/null 2>&1 || true
  else
    "$MONITOR_SAY" "$message" >/dev/null 2>&1 || true
  fi
  return 0
}

# Refuses timing knobs that cannot bound the wait; a zero interval would spin
# and a zero timeout would monitor nothing.
#shellcheck disable=SC2329
utm_monitor_require_timing() {
  local value="$1" label="$2"
  case "$value" in
  '' | *[!0-9]* | 0)
    print_error "$label must be a positive whole number of seconds, got '$value'"
    return 1
    ;;
  esac
  return 0
}

# Seconds left before the current deadline, never negative.
#shellcheck disable=SC2329
utm_monitor_remaining() {
  local left=$((MONITOR_DEADLINE - SECONDS))
  if [[ "$left" -lt 0 ]]; then
    left=0
  fi
  printf '%s' "$left"
}

# One probe may spend at most half the remaining budget connecting to `ssh`, and
# the same again waiting for a reply, so a connection that hangs cannot outlive
# the deadline.
#shellcheck disable=SC2329
utm_monitor_connect_timeout() {
  local half=0
  half=$(($(utm_monitor_remaining) / 2))
  if [[ "$half" -lt 1 ]]; then
    half=1
  fi
  if [[ "$half" -gt 10 ]]; then
    half=10
  fi
  printf '%s' "$half"
}

# The remote command reports the guest's phases and, after them, the tail of each
# log. Only ssh's own status says whether the remote command ran at all, so an
# optional log that does not exist yet must never turn a readable set of phases
# into a transport failure: each tail tolerates a missing file, and a genuine
# failure still comes back as ssh's nonzero status.
#shellcheck disable=SC2329
utm_monitor_probe_command() {
  local share_dir="$1" run_dir="$2" run_id="$3"
  if [[ -z "$share_dir" || -z "$run_dir" || -z "$run_id" ]]; then
    print_error "The SSH monitor needs the guest share directory, the guest run directory and the run id"
    return 1
  fi
  printf "b=\$(cat '%s/bootstrap.phase' 2>/dev/null); f=\$(cat '%s/phase' 2>/dev/null); o=no; if [ -f '%s/finish-setup.ok' ]; then if grep -qxF 'run=%s' '%s/finish-setup.ok' && grep -qxF 'completed=finish-setup' '%s/finish-setup.ok'; then o=yes; else o=invalid; fi; fi; printf 'bootstrap=%%s\\nfinish=%%s\\nok=%%s\\n' \"\${b:-unknown}\" \"\${f:-unknown}\" \"\$o\"; tail -n 6 '%s/bootstrap.log' 2>/dev/null || true; tail -n 6 '%s/finish-setup.log' 2>/dev/null || true\n" \
    "$share_dir" "$run_dir" "$run_dir" "$run_id" "$run_dir" "$run_dir" "$share_dir" "$run_dir"
}

#shellcheck disable=SC2329
utm_monitor_ssh_options() {
  local connect_timeout="$1"
  local -a extra=()
  if [[ -n "$MONITOR_KEY" ]]; then
    extra=(-o IdentitiesOnly=yes -i "$MONITOR_KEY")
  fi
  MONITOR_SSH_OPTIONS=(
    -F /dev/null
    -o BatchMode=yes
    -o StrictHostKeyChecking=yes
    -o UserKnownHostsFile="$MONITOR_KNOWN_HOSTS"
    -o GlobalKnownHostsFile=/dev/null
    -o UpdateHostKeys=no
    -o PasswordAuthentication=no
    -o KbdInteractiveAuthentication=no
    -o ConnectTimeout="$connect_timeout"
    -o ConnectionAttempts=1
    -o ServerAliveInterval="$connect_timeout"
    -o ServerAliveCountMax=1
  )
  MONITOR_SSH_OPTIONS+=(${extra[@]+"${extra[@]}"})
  return 0
}

#shellcheck disable=SC2329
utm_monitor_probe() {
  local connect_timeout=""
  if [[ -z "$MONITOR_KNOWN_HOSTS" || -z "$MONITOR_TARGET" ]]; then
    print_error "The SSH monitor has no verified guest endpoint or no isolated known_hosts; refusing to connect"
    return 1
  fi
  connect_timeout="$(utm_monitor_connect_timeout)"
  utm_monitor_ssh_options "$connect_timeout"
  "$MONITOR_SSH" ${MONITOR_SSH_OPTIONS[@]+"${MONITOR_SSH_OPTIONS[@]}"} "$MONITOR_TARGET" "$MONITOR_PROBE" 2>&1
}

# Sleeps for the poll interval, shortened so the deadline is never overshot.
#shellcheck disable=SC2329
utm_monitor_sleep() {
  local interval="$MONITOR_POLL_SECONDS" remaining=""
  remaining="$(utm_monitor_remaining)"
  if [[ "$interval" -gt "$remaining" ]]; then
    interval="$remaining"
  fi
  if [[ "$interval" -gt 0 ]]; then
    sleep "$interval"
  fi
  return 0
}

# 0 the finish marker appeared with matching phases, 1 the guest reported a
# failure or contradictory evidence, 3 the wall-clock deadline passed first.
#shellcheck disable=SC2329
utm_monitor_wait() {
  local failures=0 output="" line="" progress="" last_progress=""
  local bootstrap_phase="" finish_phase="" finish_ok=""
  local last_bootstrap="" last_finish="" remaining=0
  local -a lines=()
  if ! utm_monitor_require_timing "$MONITOR_POLL_SECONDS" "The monitor poll interval"; then
    return 1
  fi
  if ! utm_monitor_require_timing "$MONITOR_TIMEOUT_SECONDS" "The monitor timeout"; then
    return 1
  fi
  MONITOR_DEADLINE=$((SECONDS + MONITOR_TIMEOUT_SECONDS))
  utm_monitor_log "Monitoring $MONITOR_TARGET over strictly verified SSH for at most $MONITOR_TIMEOUT_SECONDS seconds, polling every $MONITOR_POLL_SECONDS"
  while :; do
    if [[ "$(utm_monitor_remaining)" -le 0 ]]; then
      break
    fi
    if ! output="$(utm_monitor_probe)"; then
      failures=$((failures + 1))
      if [[ "$failures" -eq 1 || $((failures % 4)) -eq 0 ]]; then
        remaining="$(utm_monitor_remaining)"
        utm_monitor_log "Strictly verified SSH to $MONITOR_TARGET is not answering yet ($failures attempt(s), ${remaining}s left); host-key verification is never weakened or skipped"
        while IFS= read -r line; do
          utm_monitor_log "  ssh: $line"
        done <<<"$output"
      fi
      utm_monitor_sleep
      continue
    fi
    failures=0
    lines=()
    while IFS= read -r line; do
      lines+=("$line")
    done <<<"$output"
    bootstrap_phase="${lines[0]:-}"
    finish_phase="${lines[1]:-}"
    finish_ok="${lines[2]:-}"
    bootstrap_phase="${bootstrap_phase#bootstrap=}"
    finish_phase="${finish_phase#finish=}"
    finish_ok="${finish_ok#ok=}"
    if [[ "$bootstrap_phase" != "$last_bootstrap" ]]; then
      last_bootstrap="$bootstrap_phase"
      utm_monitor_log "Guest bootstrap phase: ${bootstrap_phase:-unknown}"
    fi
    if [[ "$finish_phase" != "$last_finish" ]]; then
      last_finish="$finish_phase"
      utm_monitor_log "Guest finish phase: ${finish_phase:-unknown}"
      if [[ "$finish_phase" == setup-running* ]]; then
        utm_monitor_say "Finish setup is running in the virtual machine. Answer its prompts in the virtual machine window."
      fi
    fi
    progress=""
    local index=3
    for ((index = 3; index < ${#lines[@]}; index += 1)); do
      progress="$progress
${lines[index]}"
    done
    if [[ -n "$progress" && "$progress" != "$last_progress" ]]; then
      last_progress="$progress"
      while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        utm_monitor_log "  guest: $line"
      done <<<"$progress"
    fi
    case "$finish_ok" in
    yes)
      if [[ "$bootstrap_phase" == "installer-succeeded" && "$finish_phase" == "setup-succeeded" ]]; then
        utm_monitor_log "finish-setup.ok carries run=$MONITOR_RUN_ID and completed=finish-setup, and the guest reports installer-succeeded and setup-succeeded"
        return 0
      fi
      utm_monitor_log_error "finish-setup.ok appeared while the guest reports bootstrap '$bootstrap_phase' and finish '$finish_phase'; a success marker never overrides a failed or unfinished phase, so this run is not a success"
      return 1
      ;;
    invalid)
      utm_monitor_log_error "The guest's finish-setup.ok does not carry 'run=$MONITOR_RUN_ID' and 'completed=finish-setup'; refusing to read a stale or foreign marker as success"
      return 1
      ;;
    esac
    case "$bootstrap_phase" in
    installer-failed* | failed-*)
      utm_monitor_log_error "The guest bootstrap reported '$bootstrap_phase'"
      return 1
      ;;
    esac
    case "$finish_phase" in
    setup-failed*)
      utm_monitor_log_error "The guest finish step reported '$finish_phase'"
      return 1
      ;;
    esac
    utm_monitor_sleep
  done
  utm_monitor_log_error "No finish marker appeared within $MONITOR_TIMEOUT_SECONDS seconds; the run is still open in the guest, so inspect the window before deleting anything"
  return 3
}
