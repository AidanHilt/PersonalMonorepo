#!/bin/bash
# Harness for finish-setup, run as the flake check "finish-setup-test".
#
# It runs the REAL built script against a throwaway HOME and monorepo path, with
# the side-effecting commands it calls (sudo, curl, git, darwin-rebuild, rclone,
# open, sleep, reboot) replaced by logging stubs on PATH. Nothing here reaches
# the network, reboots, opens a GUI, or invokes Nix.

failures=0

# The stub interpreter has to be an absolute store bash: build sandboxes have no
# /bin/bash, and the harness itself is run by store bash.
: "${PKG_bash:=}" # runtime-dependency placeholder, substituted at build time

if [[ -z "${SCRIPT_PACKAGE:-}" ]]; then
  printf '%s\n' 'finish-setup: SCRIPT_PACKAGE must be set; this harness needs the built script' >&2
  exit 1
fi

SCRIPT="$SCRIPT_PACKAGE/bin/finish-setup"

fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
  return 0
}

assert_status() {
  local actual="$1" expected="$2" label="$3" output="${4:-}"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected exit $expected, got $actual"
    if [[ -n "$output" && -f "$output" ]]; then
      printf -- '--- %s ---\n' "$output" >&2
      cat -- "$output" >&2
    fi
  fi
  return 0
}

assert_output_contains() {
  local file="$1" literal="$2" label="$3"
  if ! grep -q -F -- "$literal" "$file"; then
    fail "$label: expected '$literal' in the output"
  fi
  return 0
}

assert_output_lacks() {
  local file="$1" literal="$2" label="$3"
  if grep -q -F -- "$literal" "$file"; then
    fail "$label: unexpected '$literal' in the output"
  fi
  return 0
}

assert_ran() {
  local command="$1" label="$2"
  if ! grep -q -- "^$command " "$STUB_LOG"; then
    fail "$label: $command was never called"
  fi
  return 0
}

assert_logged() {
  local line="$1" label="$2"
  if ! grep -qxF -- "$line" "$STUB_LOG"; then
    fail "$label: expected '$line' to run"
  fi
  return 0
}

assert_not_logged() {
  local line="$1" label="$2"
  if grep -qxF -- "$line" "$STUB_LOG"; then
    fail "$label: did not expect '$line' to run"
  fi
  return 0
}

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

STUBS="$WORK_DIR/stubs"
STUB_LOG="$WORK_DIR/stub.log"
REPO="$WORK_DIR/PersonalMonorepo"
mkdir -p "$STUBS" "$REPO"

cat >"$STUBS/_stub" <<'STUB'
#!${PKG_bash}/bin/bash
printf '%s\n' "${0##*/} $*" >>"$STUB_LOG"
exit 0
STUB
chmod +x "$STUBS/_stub"
for command in curl darwin-rebuild git open reboot rclone sleep sudo; do
  ln -s _stub "$STUBS/$command"
done

run_finish() {
  # run_finish <outfile> <inputfile> [args...]
  local out="$1" input="$2" home
  shift 2
  home="$WORK_DIR/home-$(basename "$out" .out)"
  mkdir -p "$home"
  : >"$STUB_LOG"
  local status=0
  if PATH="$STUBS:$PATH" \
    HOME="$home" \
    PERSONAL_MONOREPO_LOCATION="$REPO" \
    STUB_LOG="$STUB_LOG" \
    "$SCRIPT" "$@" >"$out" 2>&1 <"$input"; then
    status=0
  else
    status=$?
  fi
  printf '%s\n' "$status"
}

# --- --no-reboot skips the prompt and the reboot ---------------------------

input="$WORK_DIR/no-reboot.in"
printf 'n\nn\nn\n' >"$input"
out="$WORK_DIR/no-reboot.out"
status="$(run_finish "$out" "$input" --no-reboot)"
assert_status "$status" 0 "--no-reboot: exit status" "$out"
assert_output_contains "$out" "Reboot skipped" "--no-reboot: reports skipped reboot"
assert_output_lacks "$out" "Would you like to reboot now?" "--no-reboot: no reboot prompt"
assert_not_logged "sudo reboot" "--no-reboot"
assert_not_logged "rclone bisync" "--no-reboot"

# --- the default flow still prompts, and declining leaves the machine up ---

input="$WORK_DIR/default-reboot-no.in"
printf 'n\nn\nn\nn\n' >"$input"
out="$WORK_DIR/default-reboot-no.out"
status="$(run_finish "$out" "$input")"
assert_status "$status" 0 "default: exit status" "$out"
assert_output_contains "$out" "Would you like to reboot now? (y/n):" "default: prompts for the reboot"
assert_output_contains "$out" "Please remember to reboot your computer soon." "default: declining asks for a reboot later"
assert_output_lacks "$out" "Rebooting in 5 seconds" "default: declining does not reboot"
assert_not_logged "sudo reboot" "default: declining"

# --- the default flow still reboots when accepted -------------------------

input="$WORK_DIR/default-reboot-yes.in"
printf 'n\nn\nn\ny\n' >"$input"
out="$WORK_DIR/default-reboot-yes.out"
status="$(run_finish "$out" "$input")"
assert_status "$status" 0 "reboot accepted: exit status" "$out"
assert_output_contains "$out" "Rebooting in 5 seconds" "reboot accepted: announces the reboot"
assert_logged "sudo reboot" "reboot accepted"

# --- the agenix path drives the commands it shells out to -----------------

input="$WORK_DIR/agenix.in"
printf 'y\nkn\nn\n' >"$input"
out="$WORK_DIR/agenix.out"
status="$(run_finish "$out" "$input" --no-reboot)"
assert_status "$status" 0 "agenix path: exit status" "$out"
assert_ran sudo "agenix path (ssh-keygen)"
assert_logged "sudo ssh-keygen -A" "agenix path"
assert_ran curl "agenix path (host key upload)"
assert_logged "git -C $REPO pull" "agenix path"
assert_logged "darwin-rebuild switch --flake $REPO/nix/mono-flake" "agenix path"

# --- help documents the new flag without changing the script's purpose ----

out="$WORK_DIR/help.out"
status="$(run_finish "$out" /dev/null --help)"
assert_status "$status" 0 "help: exit status" "$out"
assert_output_contains "$out" "--no-reboot" "help: lists --no-reboot"
assert_output_contains "$out" "Finish setting up a freshly installed Mac" "help: keeps the description"

if [[ "$failures" -ne 0 ]]; then
  printf '%s failure(s)\n' "$failures" >&2
  exit 1
fi

exit 0
