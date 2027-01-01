#!/bin/bash
# Harness for kubernetes-update-kubeconfig, run as the flake check
# "kubernetes-update-kubeconfig-test" (see mkTest in nix/scripts/flake.nix).
#
# It runs the REAL assembled script against a throwaway monorepo tree and
# kubeconfig, through the BUILD-TIME stub variant ($SCRIPT_UNDER_TEST) whose
# `nix` and `age` are fixtures driven by FAKE_NIX_JSON / FAKE_NIX_STATUS /
# FAKE_AGE_STATUS -- neither can run in a build sandbox, and the age stub echoes
# its stdin, so the produced ciphertext is the stripped kubeconfig and is
# asserted on with the real yq. Nothing here touches live secrets or a host.

: "${EXE_yq_go:=}" # runtime-dependency placeholder, substituted at build time
readonly YQ="${EXE_yq_go}"

failures=0

if [[ -z "${SCRIPT_UNDER_TEST:-}" || -z "$YQ" ]]; then
  printf '%s\n' 'kubernetes-update-kubeconfig: SCRIPT_UNDER_TEST and EXE_yq_go must be set; this harness needs the stub build and yq' >&2
  exit 1
fi

SCRIPT="$SCRIPT_UNDER_TEST/bin/kubernetes-update-kubeconfig"

fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
  return 0
}

assert_status() {
  # assert_status <actual> <expected> <label> [output file]
  local actual="$1" expected="$2" label="$3" output="${4:-}"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected exit $expected, got $actual"
    dump_output "$label" "$output"
  fi
  return 0
}

assert_failed() {
  # assert_failed <actual> <label> [output file]
  local actual="$1" label="$2" output="${3:-}"
  if [[ "$actual" == "0" ]]; then
    fail "$label: expected a non-zero exit, got 0"
    dump_output "$label" "$output"
  fi
  return 0
}

dump_output() {
  local label="$1" output="${2:-}"
  if [[ -n "$output" && -f "$output" ]]; then
    printf -- '--- %s ---\n' "$output" >&2
    cat -- "$output" >&2
  fi
  return 0
}

assert_value() {
  # assert_value <yaml file> <yq expression> <expected> <label>
  local file="$1" expression="$2" expected="$3" label="$4" actual
  actual="$("$YQ" eval "$expression" "$file" 2>/dev/null)" || actual="<yq failed>"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected $expression to be '$expected', got '$actual'"
  fi
  return 0
}

assert_file_contains() {
  local file="$1" literal="$2" label="$3"
  if [[ ! -f "$file" ]] || ! grep -q -F -- "$literal" "$file"; then
    fail "$label: expected '$literal' in ${file##*/}"
  fi
  return 0
}

assert_file_lacks() {
  local file="$1" literal="$2" label="$3"
  if [[ -f "$file" ]] && grep -q -F -- "$literal" "$file"; then
    fail "$label: '$literal' must not appear in ${file##*/}"
  fi
  return 0
}

assert_same_content() {
  local file="$1" reference="$2" label="$3"
  if ! cmp -s -- "$file" "$reference"; then
    fail "$label: content differs from ${reference##*/}"
  fi
  return 0
}

assert_absent() {
  local path="$1" label="$2"
  if [[ -e "$path" ]]; then
    fail "$label: ${path##*/} must not exist"
  fi
  return 0
}

assert_dir_holds_only() {
  # assert_dir_holds_only <dir> <comma-separated names> <label>
  local dir="$1" expected="$2" label="$3" entry actual=""
  while IFS= read -r entry; do
    actual="$actual${actual:+,}${entry##*/}"
  done < <(find "$dir" -mindepth 1 -maxdepth 1 | sort)
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected [$expected] in ${dir##*/}, got [$actual]"
  fi
  return 0
}

WORK_DIR="$(mktemp -d)"
trap 'rm -rf -- "$WORK_DIR"' EXIT

REPO="$WORK_DIR/monorepo"
SECRETS_DIR="$REPO/nix/mono-flake/secrets"
SECRETS_FILE="$SECRETS_DIR/secrets.nix"
DEST="$SECRETS_DIR/kubeconfig.age"
KUBECONFIG_FILE="$WORK_DIR/config.yaml"
KUBECONFIG_REFERENCE="$WORK_DIR/config.reference.yaml"
TMP_FIXTURE="$WORK_DIR/tmp"
STUB_BIN="$WORK_DIR/bin"
UPDATE_LOG="$WORK_DIR/update.log"
BASE_PATH="$PATH"

mkdir -p "$TMP_FIXTURE" "$STUB_BIN" "$WORK_DIR/home" "$SECRETS_DIR"

DEFAULT_NIX_JSON='{"adguardhome.age":{"publicKeys":["age1notused"]},"kubeconfig.age":{"publicKeys":["age1first","age1second"]}}'

export PERSONAL_MONOREPO_LOCATION="$REPO"
export HOME="$WORK_DIR/home"
export KUBECONFIG="$KUBECONFIG_FILE"
export TMPDIR="$TMP_FIXTURE"
export UPDATE_LOG
export PATH="$STUB_BIN:$BASE_PATH"
export FAKE_NIX_JSON="$DEFAULT_NIX_JSON"
export FAKE_NIX_STATUS=""
export FAKE_AGE_STATUS=""

cat >"$STUB_BIN/update" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' 'update ran' >>"$UPDATE_LOG"
STUB
chmod 0755 "$STUB_BIN/update"

# A PATH with every command the harness needs and no `update` at all, so "the
# update command is missing" is a fact of the fixture, not of the build host.
NO_UPDATE_BIN="$WORK_DIR/bin-no-update"
mkdir -p "$NO_UPDATE_BIN"
for command_name in basename cat chmod cmp cp find grep ls mkdir mktemp mv paste rm sort wc; do
  ln -s "$(command -v "$command_name")" "$NO_UPDATE_BIN/$command_name"
done

write_kubeconfig() {
  cat >"$KUBECONFIG_FILE" <<'EOF'
apiVersion: v1
kind: Config
current-context: kind-qa-cluster
clusters:
  - name: qa-cluster
    cluster:
      server: https://127.0.0.1:6443
contexts:
  - name: kind-qa-cluster
    context:
      cluster: qa-cluster
      user: qa-cluster-admin
users:
  - name: qa-cluster-admin
    user:
      token: SECRET_TOKEN_MARKER
EOF
  cp -- "$KUBECONFIG_FILE" "$KUBECONFIG_REFERENCE"
}

reset_fixtures() {
  rm -rf -- "$REPO" "$TMP_FIXTURE"
  mkdir -p "$SECRETS_DIR" "$TMP_FIXTURE"
  rm -f -- "$UPDATE_LOG"
  cat >"$SECRETS_FILE" <<'EOF'
{
  "kubeconfig.age".publicKeys = [ "age1example" ];
}
EOF
  write_kubeconfig
  FAKE_NIX_JSON="$DEFAULT_NIX_JSON"
  FAKE_NIX_STATUS=""
  FAKE_AGE_STATUS=""
  KUBECONFIG="$KUBECONFIG_FILE"
  PATH="$STUB_BIN:$BASE_PATH"
}

run_script() {
  # run_script <outfile> <stdin file> [args...]: runs the stub build against the
  # fixture tree, capturing both streams, and prints its exit status.
  local out="$1" input="$2"
  shift 2
  local status=0
  if "$SCRIPT" "$@" >"$out" 2>&1 <"$input"; then
    status=0
  else
    status=$?
  fi
  printf '%s\n' "$status"
}

printf 'y\n' >"$WORK_DIR/yes.in"
printf 'n\n' >"$WORK_DIR/no.in"

# --- the happy path: stripped, encrypted, then update on request ---

reset_fixtures
out="$WORK_DIR/yes.out"
status="$(run_script "$out" "$WORK_DIR/yes.in")"
assert_status "$status" 0 "yes: exit status" "$out"
assert_value "$DEST" '.current-context' "null" "yes: current-context stripped"
assert_value "$DEST" '.contexts[0].name' "kind-qa-cluster" "yes: contexts kept"
assert_value "$DEST" '.clusters[0].cluster.server' "https://127.0.0.1:6443" "yes: cluster entry kept"
assert_value "$DEST" '.users[0].user.token' "SECRET_TOKEN_MARKER" "yes: users kept"
assert_file_contains "$out" "2 recipient(s)" "yes: recipients taken from secrets.nix for kubeconfig.age only"
assert_file_lacks "$out" "SECRET_TOKEN_MARKER" "yes: no plaintext logged"
assert_same_content "$KUBECONFIG_FILE" "$KUBECONFIG_REFERENCE" "yes: source kubeconfig unmodified"
assert_file_contains "$UPDATE_LOG" "update ran" "yes: update ran after a 'y'"
assert_dir_holds_only "$SECRETS_DIR" "kubeconfig.age,secrets.nix" "yes: no temporary file left next to the ciphertext"
assert_dir_holds_only "$TMP_FIXTURE" "" "yes: no temporary file left in TMPDIR"

# --- the prompt defaults to no ---

reset_fixtures
out="$WORK_DIR/no.out"
status="$(run_script "$out" "$WORK_DIR/no.in")"
assert_status "$status" 0 "no: exit status" "$out"
assert_absent "$UPDATE_LOG" "no: update skipped on 'n'"
assert_file_contains "$out" "Not running update" "no: reports the skipped update"
assert_value "$DEST" '.current-context' "null" "no: ciphertext still replaced"

reset_fixtures
out="$WORK_DIR/eof.out"
status="$(run_script "$out" /dev/null)"
assert_status "$status" 0 "eof: exit status" "$out"
assert_absent "$UPDATE_LOG" "eof: empty answer defaults to no"

# --- --no-update skips the prompt entirely ---

reset_fixtures
out="$WORK_DIR/no-update.out"
status="$(run_script "$out" "$WORK_DIR/yes.in" --no-update)"
assert_status "$status" 0 "no-update: exit status" "$out"
assert_absent "$UPDATE_LOG" "no-update: update not run even on a 'y'"
assert_file_contains "$out" "--no-update" "no-update: reports the skip"

# --- a failed encryption leaves the existing ciphertext alone ---

reset_fixtures
printf '%s\n' 'OLD-CIPHERTEXT' >"$WORK_DIR/old-ciphertext.ref"
cp -- "$WORK_DIR/old-ciphertext.ref" "$DEST"
FAKE_AGE_STATUS=7
out="$WORK_DIR/age-failure.out"
status="$(run_script "$out" "$WORK_DIR/yes.in")"
assert_failed "$status" "age failure: exit status" "$out"
assert_same_content "$DEST" "$WORK_DIR/old-ciphertext.ref" "age failure: existing ciphertext preserved"
assert_file_contains "$out" "left untouched" "age failure: names the kept file"
assert_dir_holds_only "$SECRETS_DIR" "kubeconfig.age,secrets.nix" "age failure: temporary file cleaned up"
assert_dir_holds_only "$TMP_FIXTURE" "" "age failure: recipients file cleaned up"
assert_absent "$UPDATE_LOG" "age failure: update never runs"

# --- nothing to encrypt for ---

reset_fixtures
printf '%s\n' 'OLD-CIPHERTEXT' >"$DEST"
FAKE_NIX_JSON='{"adguardhome.age":{"publicKeys":["age1notused"]}}'
out="$WORK_DIR/no-keys.out"
status="$(run_script "$out" "$WORK_DIR/yes.in")"
assert_failed "$status" "no recipients: exit status" "$out"
assert_file_contains "$out" "No public keys found" "no recipients: names the missing key"
assert_file_contains "$DEST" "OLD-CIPHERTEXT" "no recipients: existing ciphertext preserved"

reset_fixtures
FAKE_NIX_STATUS=1
out="$WORK_DIR/nix-failure.out"
status="$(run_script "$out" "$WORK_DIR/yes.in")"
assert_failed "$status" "nix failure: exit status" "$out"
assert_file_contains "$out" "Failed to evaluate" "nix failure: names secrets.nix"
assert_absent "$DEST" "nix failure: no ciphertext written"

# --- unusable inputs fail closed before anything is written ---

reset_fixtures
KUBECONFIG="$WORK_DIR/one.yaml:$WORK_DIR/two.yaml"
out="$WORK_DIR/ambiguous.out"
status="$(run_script "$out" "$WORK_DIR/yes.in")"
assert_failed "$status" "ambiguous KUBECONFIG: exit status" "$out"
assert_file_contains "$out" "more than one file" "ambiguous KUBECONFIG: rejected"
assert_absent "$DEST" "ambiguous KUBECONFIG: no ciphertext written"

reset_fixtures
KUBECONFIG="$WORK_DIR/missing.yaml"
out="$WORK_DIR/missing.out"
status="$(run_script "$out" "$WORK_DIR/yes.in")"
assert_failed "$status" "missing kubeconfig: exit status" "$out"
assert_file_contains "$out" "does not exist" "missing kubeconfig: rejected"
assert_absent "$DEST" "missing kubeconfig: no ciphertext written"

reset_fixtures
rm -f -- "$SECRETS_FILE"
out="$WORK_DIR/no-secrets-nix.out"
status="$(run_script "$out" "$WORK_DIR/yes.in")"
assert_failed "$status" "missing secrets.nix: exit status" "$out"
assert_absent "$DEST" "missing secrets.nix: no ciphertext written"

# --- an unset KUBECONFIG falls back to ~/.kube/config ---

reset_fixtures
mkdir -p "$HOME/.kube"
cp -- "$KUBECONFIG_FILE" "$HOME/.kube/config"
KUBECONFIG=""
out="$WORK_DIR/default-path.out"
status="$(run_script "$out" "$WORK_DIR/no.in")"
assert_status "$status" 0 "default path: exit status" "$out"
assert_file_contains "$out" "KUBECONFIG is not set" "default path: reports the fallback"
assert_value "$DEST" '.current-context' "null" "default path: current-context stripped"

# --- a requested update that cannot run is an error ---

reset_fixtures
PATH="$NO_UPDATE_BIN"
out="$WORK_DIR/no-update-binary.out"
status="$(run_script "$out" "$WORK_DIR/yes.in")"
assert_status "$status" 1 "missing update: exit status" "$out"
assert_file_contains "$out" "not on PATH" "missing update: names the missing command"
assert_value "$DEST" '.current-context' "null" "missing update: ciphertext written before the failure"

# --- flags ---

reset_fixtures
out="$WORK_DIR/help.out"
status="$(run_script "$out" /dev/null --help)"
assert_status "$status" 0 "help: exit status" "$out"
assert_file_contains "$out" "--no-update" "help: documents --no-update"
assert_file_contains "$out" "current-context" "help: documents the strip"
assert_absent "$DEST" "help: nothing written"

out="$WORK_DIR/unknown.out"
status="$(run_script "$out" /dev/null --bogus)"
assert_failed "$status" "unknown argument: exit status" "$out"
assert_absent "$DEST" "unknown argument: nothing written"

if [[ "$failures" -ne 0 ]]; then
  printf '%s failure(s)\n' "$failures" >&2
  exit 1
fi

exit 0
