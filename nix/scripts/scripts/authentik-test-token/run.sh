#!/bin/bash

#include printing-and-output
#include args-and-help

set -euo pipefail

# The token is the ONLY thing this script writes to stdout: the intended use is
#   TOKEN="$(authentik-test-token --entry http-jwt-fixture ...)"
# so a stray status or error line on stdout would end up inside the token.
# Every print_* call below therefore redirects to stderr.
#
# The Vault contract is shared with the miura-auth Terraform module: one KV
# entry per fixture audience, named by the audience string, holding that
# audience's Authentik provider client_id/client_secret and optionally
# default_scopes. This script only ever reads it -- creating providers, scope
# mappings or groups is Terraform's job, not this script's.
readonly VAULT_MOUNT="miura-auth"
readonly DEFAULT_SCOPES="openid profile"

readonly JQ_ACCESS_TOKEN='.access_token // empty'
# KV v2 nests the payload under data.data, KV v1 keeps it at data. An array
# value is rendered space-separated so a list-typed default_scopes behaves like
# a string one.
# shellcheck disable=SC2016 # single-quoted on purpose: this is jq syntax, not shell
readonly JQ_VAULT_FIELD='(.data.data[$key] // .data[$key] // empty) | if type == "array" then join(" ") else tostring end'

# A flag that is not given keeps the environment value, the same shape
# argocd-create-master-stack uses for MONOREPO_BRANCH. Set before args_parse so
# --authentik-url overrides it.
AUTHENTIK_URL="${AUTHENTIK_URL:-}"

ENTRY=""
SCOPES=""

args_description "Mints an Authentik client_credentials JWT for a miura fixture and prints only the token on stdout. The OAuth2 client credentials are read from Vault KV mount '${VAULT_MOUNT}' at path <entry>; the same <entry> is the Authentik provider slug and the fixture's expected audience. See kubernetes/operators/operators/miura/test/api/README.md for where the token goes."
args_example "$(basename "$0") --entry http-jwt-fixture --authentik-url https://iam.example.internal"
args_example "$(basename "$0") --entry http-jwt-fixture --authentik-url https://iam.example.internal --scopes fixture:read"
args_value "-e" "--entry" ENTRY "ENTRY" "Audience, Vault KV entry and Authentik application slug -- all the same string (required)"
args_value "-u" "--authentik-url" AUTHENTIK_URL "URL" "Base URL of the Authentik instance, with no trailing slash (default: \$AUTHENTIK_URL)"
args_value "-s" "--scopes" SCOPES "SCOPES" "Scopes to request, comma- or space-separated; replaces the default (default: the Vault entry's default_scopes, else '${DEFAULT_SCOPES}')"

args_parse "$@" || {
  rc=$?
  exit "$(args_rc "$rc")"
}

die() {
  print_error "$1" >&2
  exit 1
}

if [[ -z "$ENTRY" ]]; then
  print_error "--entry is required" >&2
  echo "Use -h or --help for usage information" >&2
  exit 2
fi

if [[ -z "$AUTHENTIK_URL" ]]; then
  print_error "--authentik-url is required (or set AUTHENTIK_URL)" >&2
  echo "Use -h or --help for usage information" >&2
  exit 2
fi
# A trailing slash in the base URL would double up in the token URL path.
AUTHENTIK_URL="${AUTHENTIK_URL%/}"

# The token endpoint is GLOBAL, with no provider slug in the path: the client
# credentials identify the provider (Authentik's machine-to-machine docs specify
# POST <host>/application/o/token/, grant_type=client_credentials, with
# client_id/client_secret as form parameters). The per-slug
# /application/o/<entry>/token/ form answers HTTP 405 with an empty body for a
# POST on the Authentik build deployed on staging (2026-12-08 live run), so it
# is not used here. ENTRY still selects the Vault payload and the credentials
# inside it. The per-slug prefix remains correct for the
# issuer/jwks/authorize/.well-known surfaces -- those are separate URLs, and
# miura's operator flags and the RA still use them.
readonly TOKEN_URL="${AUTHENTIK_URL}/application/o/token/"

# Reads one key out of the KV payload, KV v2 shape first, KV v1 shape second.
vault_field() {
  local key="$1"
  jq -r --arg key "$key" "$JQ_VAULT_FIELD" <<<"$vault_json"
}

print_status "vault read: ${VAULT_MOUNT}/${ENTRY}" >&2
if ! vault_json="$(vault kv get -mount="$VAULT_MOUNT" -format=json "$ENTRY")"; then
  die "vault read failed for '${VAULT_MOUNT}/${ENTRY}'. If the message above reports the mount or path as missing, the '${VAULT_MOUNT}' KV mount has not been provisioned yet: apply the miura-auth Terraform module (terragrunt) first."
fi

client_id="$(vault_field client_id)" || die "jq parse failed on the vault payload for '${VAULT_MOUNT}/${ENTRY}'"
client_secret="$(vault_field client_secret)" || die "jq parse failed on the vault payload for '${VAULT_MOUNT}/${ENTRY}'"

if [[ -z "$client_id" || -z "$client_secret" ]]; then
  die "vault read: '${VAULT_MOUNT}/${ENTRY}' is missing client_id and/or client_secret; the entry must carry both keys."
fi

if [[ -z "$SCOPES" ]]; then
  SCOPES="$(vault_field default_scopes)" || die "jq parse failed on the vault payload for '${VAULT_MOUNT}/${ENTRY}'"
fi
if [[ -z "$SCOPES" ]]; then
  SCOPES="$DEFAULT_SCOPES"
fi

# Checked before the split below: expanding an empty array under "set -u" is a
# bash 4.4+ behavior, and macOS still ships bash 3.2.
if [[ -z "${SCOPES//[[:space:],]/}" ]]; then
  die "--scopes names no scope after splitting on commas and whitespace"
fi

# Collapse whatever separators the caller used (commas, runs of whitespace) into
# the single space-delimited scope parameter the token endpoint expects.
read -r -a scope_list <<<"${SCOPES//,/ }"
SCOPES=""
for scope in "${scope_list[@]}"; do
  SCOPES="${SCOPES:+$SCOPES }$scope"
done

print_debug "scopes: ${SCOPES}" >&2
print_status "token request: POST ${TOKEN_URL} (grant_type=client_credentials)" >&2

# Authentik machine-to-machine clients authenticate with FORM parameters, not a
# Basic header. A Basic header is read as username:app-password, no app-password
# exists for that username, and the grant comes back 400 invalid_grant (live
# staging run, 2026-12-08 -- the second stage of the first real mint, after the
# token URL shape was fixed). The shape used here is the provider-secret form:
# grant_type, client_id and client_secret as form fields against the provider's
# auto-issued service account, which is what the miura-auth module pre-creates
# (service-account names ak-<entry>-client_credentials). The client secret is
# therefore in curl's argv as a form value -- harmless, since nothing here
# prints argv: only %{http_code} and the body are captured, and every print_*
# call goes to stderr, so the secret is never echoed.
# --silent keeps the response body alone on stdout (the write-out code is
# appended after a newline); --show-error keeps curl's own diagnostics, without
# which a DNS/TLS failure would look like an empty body.
if ! response="$(curl --silent --show-error \
  --header "Content-Type: application/x-www-form-urlencoded" \
  --data-urlencode "grant_type=client_credentials" \
  --data-urlencode "client_id=${client_id}" \
  --data-urlencode "client_secret=${client_secret}" \
  --data-urlencode "scope=${SCOPES}" \
  --write-out $'\n%{http_code}' \
  "$TOKEN_URL")"; then
  die "HTTP call failed: POST ${TOKEN_URL} did not complete (see curl's message above: DNS, TLS or connection error)."
fi

http_code="${response##*$'\n'}"
response_body="${response%$'\n'*}"

if [[ "$http_code" != "200" ]]; then
  die "HTTP call failed: POST ${TOKEN_URL} answered HTTP ${http_code}: ${response_body}"
fi

token="$(jq -r "$JQ_ACCESS_TOKEN" <<<"$response_body")" || die "jq parse failed: the response from ${TOKEN_URL} is not JSON"
if [[ -z "$token" ]]; then
  die "jq parse failed: no access_token in the response from ${TOKEN_URL}: ${response_body}"
fi

print_status "minted token for '${ENTRY}' from ${TOKEN_URL}; token written to stdout" >&2
printf '%s\n' "$token"
