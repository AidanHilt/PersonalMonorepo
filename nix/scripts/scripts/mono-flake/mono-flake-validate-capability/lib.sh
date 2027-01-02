#!/bin/bash
# Nix discovery and builder-capability helpers for mono-flake-validate.
#
# Reads a mono flake's target identities and requirements through `nix eval`,
# then decides which of them the caller's Nix configuration can build: the
# local system, its extra platforms and system features, plus every remote
# builder in `builders` (including an `@file` reference).

#include printing-and-output

#shellcheck disable=SC2154,SC2034
# FLAKE_DIR, NIX_BIN, JQ_BIN and ERR_FILE are owned by the including script,
# and READ_LINES is read there too.

FEATURES_UNKNOWN="-unknown-"
NIX_CONFIG_TEXT=""
LOCAL_FEATURES=""

declare -A NIX_CONFIG=()
declare -a SPLIT_WORDS=()
declare -a READ_LINES=()
declare -a LOCAL_SYSTEMS=()
declare -a BUILDER_URI=()
declare -a BUILDER_SYSTEMS=()
declare -a BUILDER_SUPPORTED=()
declare -a BUILDER_MANDATORY=()

#shellcheck disable=SC2329
trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

#shellcheck disable=SC2329
list_contains() {
  local needle="$1" item
  shift
  for item in "$@"; do
    if [[ "$item" == "$needle" ]]; then
      return 0
    fi
  done
  return 1
}

#shellcheck disable=SC2329
subset_of() {
  local needed="$1" provided="$2" feature
  local -a needed_list=()
  local -a provided_list=()
  read -r -a needed_list <<<"${needed//,/ }"
  read -r -a provided_list <<<"${provided//,/ }"
  for feature in "${needed_list[@]}"; do
    if ! list_contains "$feature" "${provided_list[@]}"; then
      return 1
    fi
  done
  return 0
}

#shellcheck disable=SC2329
split_words() {
  local -a raw=()
  local word
  SPLIT_WORDS=()
  read -r -a raw <<<"${1//,/ }"
  for word in "${raw[@]}"; do
    if [[ -n "$word" ]]; then
      SPLIT_WORDS+=("$word")
    fi
  done
}

#shellcheck disable=SC2329
read_lines() {
  local line
  READ_LINES=()
  while IFS= read -r line; do
    if [[ -n "$line" ]]; then
      READ_LINES+=("$line")
    fi
  done <<<"$1"
}

#shellcheck disable=SC2329
attr_name() {
  local name="$1"
  if [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_-]*$ ]]; then
    printf '%s' "$name"
    return 0
  fi
  name="${name//\\/\\\\}"
  name="${name//\"/\\\"}"
  printf '"%s"' "$name"
}

#shellcheck disable=SC2329
flake_ref() {
  printf '%s#%s' "$FLAKE_DIR" "$1"
}

#shellcheck disable=SC2329
nix_eval() {
  local attr="$1" apply="${2:-}"
  local -a cmd=("$NIX_BIN" eval --json)
  if [[ -n "$apply" ]]; then
    cmd+=(--apply "$apply")
  fi
  cmd+=("$(flake_ref "$attr")")
  "${cmd[@]}" 2>"$ERR_FILE"
}

#shellcheck disable=SC2329
error_detail() {
  local line last=""
  if [[ -f "$ERR_FILE" ]]; then
    while IFS= read -r line; do
      if [[ -n "$(trim "$line")" ]]; then
        last="$line"
      fi
    done <"$ERR_FILE"
  fi
  printf '%s' "${last:-unknown Nix failure}"
}

#shellcheck disable=SC2329
nix_attr_names() {
  local json
  if ! json="$(nix_eval "$1" 'builtins.attrNames')"; then
    return 1
  fi
  if ! "$JQ_BIN" -r '.[]' <<<"$json" 2>>"$ERR_FILE"; then
    printf 'unusable Nix output for %s\n' "$1" >"$ERR_FILE"
    return 1
  fi
}

#shellcheck disable=SC2329
describe_drv() {
  local attr="$1" json system features
  if ! json="$(nix_eval "$attr" 'd: { system = d.system; features = d.requiredSystemFeatures or null; }')"; then
    return 1
  fi
  if ! system="$("$JQ_BIN" -er '.system | strings' <<<"$json" 2>>"$ERR_FILE")"; then
    printf 'unusable Nix output for %s: %s\n' "$attr" "$json" >"$ERR_FILE"
    return 1
  fi
  # shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
  features="$("$JQ_BIN" -r --arg unknown "$FEATURES_UNKNOWN" \
    'if .features == null then $unknown else (.features | join(" ")) end' <<<"$json")" || return 1
  printf '%s\t%s\n' "$system" "$features"
}

#shellcheck disable=SC2329
load_nix_config() {
  local text=""
  if text="$("$NIX_BIN" config show 2>"$ERR_FILE")" && [[ -n "$text" ]]; then
    NIX_CONFIG_TEXT="$text"
    return 0
  fi
  if text="$("$NIX_BIN" show-config 2>>"$ERR_FILE")" && [[ -n "$text" ]]; then
    NIX_CONFIG_TEXT="$text"
    return 0
  fi
  return 1
}

#shellcheck disable=SC2329
parse_nix_config() {
  local line name value
  NIX_CONFIG=()
  while IFS= read -r line; do
    if [[ "$line" != *=* ]]; then
      continue
    fi
    name="${line%%=*}"
    name="${name//[[:space:]]/}"
    value="${line#*=}"
    value="${value#"${value%%[![:space:]]*}"}"
    NIX_CONFIG["$name"]="$value"
  done <<<"$NIX_CONFIG_TEXT"
}

#shellcheck disable=SC2329
config_get() {
  local key="$1"
  printf '%s' "${NIX_CONFIG[$key]:-}"
}

#shellcheck disable=SC2329
capability_setup() {
  print_error "cannot determine builder capability: $1"
  print_error "refusing to report any target as unsupported on a guess"
  exit 1
}

#shellcheck disable=SC2329
builders_add_spec() {
  local spec="$1" system_list
  local -a fields=()
  read -r -a fields <<<"$spec"
  if [[ "${#fields[@]}" -gt 8 ]]; then
    capability_setup "builders entry '$spec' has ${#fields[@]} fields, so it cannot be a single machine; put one machine per line in a file and use builders = @/path/to/machines"
  fi
  if [[ "${#fields[@]}" -lt 2 ]]; then
    capability_setup "builders entry '$spec' has no systems field"
  fi
  system_list="${fields[1]}"
  if [[ ! "$system_list" =~ ^[A-Za-z0-9_+-]+(,[A-Za-z0-9_+-]+)*$ ]]; then
    capability_setup "builders entry '$spec' does not name a system list"
  fi
  BUILDER_URI+=("${fields[0]}")
  BUILDER_SYSTEMS+=("${system_list//,/ }")
  BUILDER_SUPPORTED+=("${fields[5]:-}")
  BUILDER_MANDATORY+=("${fields[6]:-}")
}

#shellcheck disable=SC2329
builders_read_file() {
  local path="$1" line
  if [[ -z "$path" ]]; then
    path="/etc/nix/machines"
  fi
  if [[ ! -r "$path" ]]; then
    capability_setup "builders names '$path', which cannot be read"
  fi
  while IFS= read -r line; do
    line="$(trim "$line")"
    if [[ -z "$line" || "$line" == \#* ]]; then
      continue
    fi
    builders_add_spec "$line"
  done <"$path"
}

#shellcheck disable=SC2329
builders_load() {
  local raw spec
  BUILDER_URI=()
  BUILDER_SYSTEMS=()
  BUILDER_SUPPORTED=()
  BUILDER_MANDATORY=()
  raw="$(config_get builders)"
  if [[ -z "$raw" ]]; then
    return 0
  fi
  while IFS= read -r spec; do
    spec="$(trim "$spec")"
    if [[ -z "$spec" || "$spec" == \#* ]]; then
      continue
    fi
    if [[ "$spec" == @* ]]; then
      builders_read_file "${spec#@}"
      continue
    fi
    builders_add_spec "$spec"
  done <<<"$raw"
}

#shellcheck disable=SC2329
capability_init() {
  split_words "$(config_get system)"
  LOCAL_SYSTEMS=("${SPLIT_WORDS[@]}")
  split_words "$(config_get extra-platforms)"
  LOCAL_SYSTEMS+=("${SPLIT_WORDS[@]}")
  LOCAL_FEATURES="$(config_get system-features)"
  if [[ "${#LOCAL_SYSTEMS[@]}" -eq 0 ]]; then
    capability_setup "the Nix configuration reports no system"
  fi
  builders_load
}

#shellcheck disable=SC2329
capability_for() {
  local system="$1" features="$2" needed="" i
  local -a builder_systems=()
  if [[ "$features" != "$FEATURES_UNKNOWN" ]]; then
    needed="$features"
  fi
  if list_contains "$system" "${LOCAL_SYSTEMS[@]}" && subset_of "$needed" "$LOCAL_FEATURES"; then
    printf 'local'
    return 0
  fi
  for i in "${!BUILDER_URI[@]}"; do
    read -r -a builder_systems <<<"${BUILDER_SYSTEMS[$i]}"
    if ! list_contains "$system" "${builder_systems[@]}"; then
      continue
    fi
    if ! subset_of "$needed" "${BUILDER_SUPPORTED[$i]}"; then
      continue
    fi
    if ! subset_of "${BUILDER_MANDATORY[$i]}" "$needed"; then
      continue
    fi
    printf 'builder:%s' "${BUILDER_URI[$i]}"
    return 0
  done
  printf 'unsupported'
}
