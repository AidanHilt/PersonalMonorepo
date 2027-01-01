#!/bin/bash

#include printing-and-output
#include args-and-help
#include env-checks

set -euo pipefail

# Runtime-dependency placeholders (see nix/scripts/IMPLEMENTERS.md); yq-go is
# mikefarah/yq, the one whose `eval` syntax strips the context below.
: "${EXE_age:=}"   # runtime-dependency placeholder, substituted at build time
: "${EXE_jq:=}"    # runtime-dependency placeholder, substituted at build time
: "${EXE_nix:=}"   # runtime-dependency placeholder, substituted at build time
: "${EXE_yq_go:=}" # runtime-dependency placeholder, substituted at build time
readonly AGE="${EXE_age}"
readonly JQ="${EXE_jq}"
readonly NIX="${EXE_nix}"
readonly YQ="${EXE_yq_go}"

readonly SECRET_NAME="kubeconfig.age"
readonly SECRETS_SUBDIR="nix/mono-flake/secrets"

KUBECONFIG_PATH=""
SECRETS_DIR=""
SECRETS_FILE=""
DESTINATION=""
RECIPIENTS_FILE=""
TEMP_FILES=()
NO_UPDATE=false

args_description "Encrypt a local kubeconfig to $SECRETS_SUBDIR/$SECRET_NAME and, on request, run update.

The current-context entry is dropped before encryption, so the stored kubeconfig names no active context, and the recipients are the publicKeys secrets.nix declares for $SECRET_NAME. The source kubeconfig is only ever read: it is never rewritten, and no plaintext copy is written to disk or printed.

The new ciphertext is written to a temporary file in the same directory and renamed into place, so a failed encryption leaves the existing $SECRET_NAME untouched. Nothing is committed: commit the ciphertext and rebuild the hosts yourself.

After a successful replacement the script asks whether to run update (default: no), which is the only point a host is touched. --no-update skips both the prompt and the update."
args_example "$(basename "$0")"
args_example "KUBECONFIG=/etc/rancher/rke2/rke2.yaml $(basename "$0") --no-update"
args_flag "" "--no-update" NO_UPDATE "Skip the prompt and the update that would follow a successful encryption"

args_parse "$@" || {
  rc=$?
  exit "$(args_rc "$rc")"
}

cleanup_temp_files() {
  local temp_file
  for temp_file in "${TEMP_FILES[@]+"${TEMP_FILES[@]}"}"; do
    rm -f -- "$temp_file"
  done
}
trap cleanup_temp_files EXIT

die() {
  print_error "$1"
  exit 1
}

resolve_destination() {
  require_monorepo

  SECRETS_DIR="$PERSONAL_MONOREPO_LOCATION/$SECRETS_SUBDIR"
  SECRETS_FILE="$SECRETS_DIR/secrets.nix"
  DESTINATION="$SECRETS_DIR/$SECRET_NAME"

  [[ -d "$SECRETS_DIR" ]] || die "Secrets directory does not exist: $SECRETS_DIR"
  [[ -f "$SECRETS_FILE" ]] || die "secrets.nix does not exist: $SECRETS_FILE"
}

resolve_kubeconfig() {
  KUBECONFIG_PATH="${KUBECONFIG:-}"

  if [[ -z "$KUBECONFIG_PATH" ]]; then
    [[ -n "${HOME:-}" ]] || die "KUBECONFIG is not set and HOME is empty, so no default kubeconfig can be derived"
    KUBECONFIG_PATH="$HOME/.kube/config"
    print_status "KUBECONFIG is not set, using $KUBECONFIG_PATH"
  fi

  if [[ "$KUBECONFIG_PATH" == *:* ]]; then
    die "KUBECONFIG names more than one file, so which one to encrypt is ambiguous: $KUBECONFIG_PATH (point it at a single kubeconfig)"
  fi

  [[ -f "$KUBECONFIG_PATH" ]] || die "Kubeconfig does not exist: $KUBECONFIG_PATH"
  [[ -s "$KUBECONFIG_PATH" ]] || die "Kubeconfig is empty: $KUBECONFIG_PATH"
}

write_recipients() {
  local secrets_json recipient_count

  if ! secrets_json="$("$NIX" eval --json -f "$SECRETS_FILE")"; then
    die "Failed to evaluate $SECRETS_FILE"
  fi

  RECIPIENTS_FILE="$(mktemp)"
  TEMP_FILES+=("$RECIPIENTS_FILE")

  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  if ! printf '%s' "$secrets_json" | "$JQ" -r --arg name "$SECRET_NAME" '.[$name].publicKeys[]?' >"$RECIPIENTS_FILE"; then
    die "Failed to read the publicKeys of $SECRET_NAME out of $SECRETS_FILE"
  fi

  if [[ ! -s "$RECIPIENTS_FILE" ]]; then
    die "No public keys found for $SECRET_NAME in $SECRETS_FILE"
  fi

  recipient_count="$(wc -l <"$RECIPIENTS_FILE")"
  recipient_count="${recipient_count//[[:space:]]/}"
  print_status "Encrypting for $recipient_count recipient(s) declared for $SECRET_NAME"
}

encrypt_kubeconfig() {
  local temp_ciphertext

  temp_ciphertext="$(mktemp "$SECRETS_DIR/.$SECRET_NAME.XXXXXXXX")" ||
    die "Failed to create a temporary file in $SECRETS_DIR"
  TEMP_FILES+=("$temp_ciphertext")

  print_status "Stripping current-context from $KUBECONFIG_PATH"
  if ! "$YQ" eval 'del(.current-context)' "$KUBECONFIG_PATH" |
    "$AGE" --encrypt --recipients-file "$RECIPIENTS_FILE" >"$temp_ciphertext"; then
    die "Failed to encrypt $KUBECONFIG_PATH; $DESTINATION was left untouched"
  fi

  if [[ ! -s "$temp_ciphertext" ]]; then
    die "Encryption produced an empty file; $DESTINATION was left untouched"
  fi

  chmod 0644 "$temp_ciphertext"
  mv -f -- "$temp_ciphertext" "$DESTINATION"

  print_status "Wrote $DESTINATION"
  print_status "Nothing was committed: commit that file and rebuild the hosts yourself"
}

maybe_update() {
  local reply update_command

  if [[ "$NO_UPDATE" == true ]]; then
    print_status "Not running update (--no-update)"
    return 0
  fi

  printf 'Run update now? [y/N] ' >&2
  reply=""
  if ! read -r reply; then
    reply=""
  fi

  if [[ ! "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]; then
    print_status "Not running update"
    return 0
  fi

  update_command="$(command -v update || true)"
  if [[ -z "$update_command" ]]; then
    die "update is not on PATH, so nothing was run: run it yourself once it is available"
  fi

  print_status "Running $update_command"
  "$update_command"
}

resolve_destination
resolve_kubeconfig
write_recipients
encrypt_kubeconfig
maybe_update
