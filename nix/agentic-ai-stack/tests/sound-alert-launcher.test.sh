#!/usr/bin/env bash

set -uo pipefail

STACK_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB_COMMON="$STACK_ROOT/scripts/lib-common.sh"
DETACHED_LIB="$STACK_ROOT/scripts/libs/launcher-detached/lib.sh"

for lib in "$LIB_COMMON" "$DETACHED_LIB"; do
  if [ ! -r "$lib" ]; then
    printf 'sound-alert: cannot read %s\n' "$lib" >&2
    exit 1
  fi
done

failures=0

fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
  return 0
}

assert_has() {
  case "$2" in
  *"$3"*) return 0 ;;
  esac
  fail "$1: '$3' is absent from '$2'"
  return 0
}

assert_lacks() {
  case "$2" in
  *"$3"*) fail "$1: '$3' is present in '$2'" ;;
  esac
  return 0
}

work="$(mktemp -d "${TMPDIR:-/tmp}/pi-sound-alert.XXXXXX")" || exit 1
cleanup() {
  rm -rf "$work"
}
trap cleanup EXIT

mkdir -p "$work/bin" "$work/mono" "$work/run"

export PERSONAL_MONOREPO_LOCATION="$work/mono"
export PI_STACK_INSTANCE="$STACK_ROOT"
export HELPER_LOG="$work/helper.log"
: >"$HELPER_LOG"

JQ_BIN="$(command -v jq)" || {
  printf 'sound-alert: jq is not on PATH\n' >&2
  exit 1
}
export JQ_BIN

SOCKET="/tmp/pi-sound-test/alert.sock"
TOKEN="0f1e2d3c"
export PI_TEST_SOCKET="$SOCKET"
export PI_TEST_TOKEN="$TOKEN"
export PI_TEST_ARGV="$work/helper-argv.log"
: >"$PI_TEST_ARGV"

cat >"$work/bin/helper-reports" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$PI_TEST_ARGV"
info=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  --info-file)
    info="$2"
    shift 2
    ;;
  *)
    shift
    ;;
  esac
done
printf '{"socket":"%s","token":"%s"}\n' "$PI_TEST_SOCKET" "$PI_TEST_TOKEN" >"$info"
STUB

cat >"$work/bin/helper-exits" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB

cat >"$work/bin/helper-late" <<'STUB'
#!/usr/bin/env bash
info=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  --info-file)
    info="$2"
    shift 2
    ;;
  *)
    shift
    ;;
  esac
done
sleep 0.3
printf '{"socket":"%s","token":"%s"}\n' "$PI_TEST_SOCKET" "$PI_TEST_TOKEN" >"$info"
STUB

chmod +x "$work/bin/helper-reports" "$work/bin/helper-exits" "$work/bin/helper-late"

start_helper() {
  # Each launch gets its own shell: the helper function exits on failure.
  LIB_COMMON="$LIB_COMMON" bash -c '
    set -uo pipefail
    . "$LIB_COMMON"
    start_sound_alert_helper
    printf "socket=%s\n" "$PI_SOUND_ALERT_SOCKET"
    printf "token=%s\n" "$PI_SOUND_ALERT_TOKEN"
    printf "preserve=%s\n" "$PRESERVE_LIST"
    kill "$SOUND_HELPER_PID" 2>/dev/null || true
  '
}

export PRESERVE_LIST="HOME,USER"
export PI_STACK_SOUND_ALERT_HELPER_BIN="$work/bin/helper-reports"
started="$(start_helper 2>"$work/err-reports.log")"
assert_has "the helper's socket reaches the launch" "$started" "socket=$SOCKET"
assert_has "the helper's token reaches the launch" "$started" "token=$TOKEN"
assert_has "the alert variables survive the sudo hop" "$started" \
  "preserve=HOME,USER,PI_SOUND_ALERT_SOCKET,PI_SOUND_ALERT_TOKEN"

argv="$(cat "$PI_TEST_ARGV")"
assert_has "the helper is started with the info file the launch reads" "$argv" "--info-file"
assert_has "the helper is tied to the process that started it" "$argv" "--parent-pid"
assert_lacks "the token never travels on a command line" "$argv" "$TOKEN"

export PI_STACK_SOUND_ALERT_HELPER_BIN="$work/bin/helper-exits"
if start_helper >/dev/null 2>"$work/err-exits.log"; then
  fail "a helper that dies before writing its info file did not stop the launch"
fi
assert_has "a helper that dies early is reported as such" "$(cat "$work/err-exits.log")" \
  "exited before writing its startup info file"

late="$(PI_STACK_SOUND_ALERT_HELPER_BIN="$work/bin/helper-late" start_helper 2>"$work/err-late.log")"
assert_has "the launch waits for a helper that is slow to announce itself" "$late" "socket=$SOCKET"
assert_has "a slow helper's token reaches the launch too" "$late" "token=$TOKEN"

cat >"$work/bin/gen-profile" <<'STUB'
#!/usr/bin/env bash
out=""
previous=""
for arg in "$@"; do
  if [ "$previous" = "--out" ]; then
    out="$arg"
  fi
  previous="$arg"
done
printf '%s\n' "$*" >>"$PI_TEST_GEN_LOG"
printf '{}\n' >"$out"
STUB

printf '#!/usr/bin/env bash\nexit 1\n' >"$work/bin/nono"
chmod +x "$work/bin/gen-profile" "$work/bin/nono"

export PI_TEST_GEN_LOG="$work/gen-argv.log"
export PI_TEST_SUPERVISOR="$work/supervisor.sh"
export GEN_PROFILE_SH="$work/bin/gen-profile"
export BASE_PROFILE="$work/base.json"
export WORKDIR="$work"
export STATE_DIR="$work/state"
export GEN_ARGS_QUOTED=""
export RUN_DIR="$work/run"
export COMMON_PROFILE="$work/common.json"
export COMMON_PROFILE_DST="$work/common-dst.json"
export EXTRA_PATH=""
export AGENT_DIR="$work/agent"
export NONO_STATE_DIR="$work/nono-state"
export CA_BUNDLE="$work/ca.pem"
export GO_ENV_EXPORTS=""
export NONO_BIN="$work/bin/nono"
export NONO_RUN_EXTRA_FLAGS=""
export SESSION_NAME="sound-alert-test"
export PI_USER_HOME="$work/pi-home"
export PI_BIN="$work/bin/pi"
export PI_RESUME_SUFFIX=""

printf '{}\n' >"$BASE_PROFILE"
printf '{}\n' >"$COMMON_PROFILE"

DETACHED_LIB="$DETACHED_LIB" bash -c '
  set -uo pipefail
  . "$DETACHED_LIB"
  write_supervisor_script "$PI_TEST_SUPERVISOR"
' || fail "write_supervisor_script returned non-zero"

: >"$PI_TEST_GEN_LOG"
if ! PI_SOUND_ALERT_SOCKET="$SOCKET" bash "$PI_TEST_SUPERVISOR" "https://hook.example/alert" \
  >"$work/supervisor-with.log" 2>&1; then
  fail "the generated supervisor failed with the alert socket in its environment: $(cat "$work/supervisor-with.log")"
fi
granted="$(cat "$PI_TEST_GEN_LOG")"
assert_has "the detached profile is generated with the alert socket granted" "$granted" \
  "--unix-socket $SOCKET"
assert_has "the detached profile keeps the base profile the launch passes" "$granted" \
  "--base $BASE_PROFILE"

: >"$PI_TEST_GEN_LOG"
if ! bash "$PI_TEST_SUPERVISOR" "https://hook.example/alert" >"$work/supervisor-without.log" 2>&1; then
  fail "the generated supervisor failed without the alert socket: $(cat "$work/supervisor-without.log")"
fi
ungranted="$(cat "$PI_TEST_GEN_LOG")"
assert_lacks "a launch without the helper grants no alert socket" "$ungranted" "--unix-socket"

if [ "$failures" -ne 0 ]; then
  printf 'sound-alert: %s failure(s)\n' "$failures" >&2
  printf 'sound-alert: helper log follows\n' >&2
  cat "$HELPER_LOG" >&2
  exit 1
fi
printf 'sound-alert: all launcher behaviour checks passed\n'
