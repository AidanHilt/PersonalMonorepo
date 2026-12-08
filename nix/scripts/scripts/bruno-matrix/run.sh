#!/bin/bash

#include printing-and-output
#include args-and-help
#include env-checks

set -euo pipefail

# Mints every token the miura Bruno collection needs -- all four, in one command
# -- and then either runs the collection headlessly (`bru run`) or seeds the
# gitignored private environment file and opens the GUI.
#
# It also owns the one hop the collection cannot do without: the three cluster-local
# fixtures are reached through `internalUrl`, and an empty internalUrl in the
# environment file makes provisioning it this script's job (forward, probe, inject,
# trap-clean -- see the constants below).
#
# Minting itself is deliberately not implemented here: authentik-test-token owns
# that contract (OAuth2 client credentials read out of Vault KV), and this script
# only knows which four mints the collection's four token variables want. The two
# entry names below are test-artifact names owned by the miura-auth Terraform
# module's data file -- change them there first, not here:
#   nix/terraform/modules/miura-auth/data.yaml
readonly ENTRY_FIXTURE="http-jwt-fixture"
readonly ENTRY_WRONG_AUDIENCE="http-jwt-wrong"

# The four mints, one per token variable (see the collection's README, "What each
# request asserts"):
#   authToken              fixture entry, openid profile fixture:read -> 200
#   authTokenNoScope       fixture entry, its Vault default_scopes  -> 403
#   authTokenNoGroups      fixture entry, fixture:read only         -> 403
#   authTokenWrongAudience wrong entry, its default_scopes          -> 401
# `openid` keeps it an OIDC token, `profile` is what puts a `groups` claim in it,
# and `fixture:read` is the scope the http-jwt Function requires.
readonly SCOPES_FIXTURE_ALL="openid profile fixture:read"
readonly SCOPES_FIXTURE_ONLY="fixture:read"

# The collection lives next to the operator it tests, so its path is resolved from
# the monorepo root rather than from wherever this script was invoked.
readonly COLLECTION_SUBPATH="kubernetes/operators/operators/miura/test/api"
readonly TOKEN_VARIABLES=(authToken authTokenNoScope authTokenNoGroups authTokenWrongAudience)

# The three cluster-local fixtures can never answer through an external load balancer:
# their Knative Service is `Visibility: ClusterLocal`, so net-istio publishes no
# external VirtualService for it by design. The internal entry point is the
# knative-local-gateway Service in istio-system (ports 80 and 443; its Gateway listens
# on 8081 with `hosts: *` and selects the shared edge pods), so the forward below IS
# the "internal network" as far as a laptop is concerned -- and this script owns its
# lifecycle: an empty internalUrl in the environment file means "provision it",
# which is start the forward, wait for the port, inject the loopback URL into the
# run, and kill it on exit (a trap, so Ctrl-C and an exiting `bru` both clean up).
# A set internalUrl is used as-is and nothing is managed. The JWT and minimal cases
# route externally and never need the forward at all.
readonly LOCAL_GATEWAY_SERVICE="knative-local-gateway"
readonly LOCAL_GATEWAY_NAMESPACE="istio-system"
readonly LOCAL_GATEWAY_PORT="8081"
# 2026-12-08 live run: the forward's REMOTE side is the Service port, and that Service
# declares only 80/TCP and 443/TCP (`kubectl get svc -n istio-system
# knative-local-gateway`). The earlier `8081:8081` spec answered `error: Service
# knative-local-gateway does not have a service port 8081`, because 8081 is the envoy
# LISTENER port the Gateway binds, not a Service port. The local side stays 8081 so
# internalUrl (and the probe, trap and injection below) are unchanged.
readonly LOCAL_GATEWAY_SERVICE_PORT="80"
readonly LOCAL_GATEWAY_URL="http://127.0.0.1:${LOCAL_GATEWAY_PORT}"
readonly CLUSTER_LOCAL_FIXTURES="schedule, events and events-and-schedule"

# Owned-forward state, read by the EXIT trap below.
forward_pid=""
forward_log=""

ENV_NAME=""
AUTHENTIK_URL="${AUTHENTIK_URL:-}"
GUI=false
NO_MINT=false

args_description "Mints all four Authentik fixture tokens the miura Bruno collection needs and runs the collection against one environment, or seeds the private environment file for the GUI. The environment name doubles as the cluster key (staging = staging-cluster); every value it needs comes from that committed environments/<name>.bru file, so the collection itself stays credential-free."
args_example "$(basename "$0") --env staging"
args_example "$(basename "$0") --env staging --gui"
args_example "$(basename "$0") --env staging --no-mint"
args_example "$(basename "$0") --env local --authentik-url https://iam.example.internal"
args_value "" "--env" ENV_NAME "NAME" "Bruno environment name, i.e. environments/<NAME>.bru (required)"
args_value "" "--cluster" ENV_NAME "NAME" "Alias of --env: in this collection the environment name IS the cluster key"
args_value "-u" "--authentik-url" AUTHENTIK_URL "URL" "Authentik base URL to mint against, overriding the environment file's authentikUrl (default: \$AUTHENTIK_URL, else the environment file's value)"
args_flag "" "--no-mint" NO_MINT "Do not mint; reuse the token values already in environments/<name>-private.bru (for manually managed tokens)"
args_flag "" "--gui" GUI "Seed environments/<name>-private.bru with fresh tokens and open the Bruno GUI instead of running the collection"

args_parse "$@" || {
  rc=$?
  exit "$(args_rc "$rc")"
}

die() {
  print_error "$1"
  exit 1
}

# Reads one variable out of a .bru environment file. Its `vars { ... }` block is a
# flat `key: value` list (bruno's own format: TOML-ish, not TOML), and none of the
# values carry quotes or trailing comments, so matching the line is enough -- the
# whole parser this script needs is this function. Returns 1 when the key is not
# declared at all, which is how a missing variable is told apart from an empty one.
env_file_value() {
  local key="$1"
  local file="$2"
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*):[[:space:]]*(.*)$ ]] &&
      [[ "${BASH_REMATCH[1]}" == "$key" ]]; then
      printf '%s' "${BASH_REMATCH[2]}"
      return 0
    fi
  done <"$file"
  return 1
}

require_tool() {
  local tool="$1"
  local hint="$2"
  if ! command -v "$tool" >/dev/null 2>&1; then
    die "'${tool}' is not on PATH: ${hint}"
  fi
}

# Probes the forwarded port. bash's own /dev/tcp is the whole client -- no curl or nc
# dependency added -- and a refused connection is just a failed redirection, i.e.
# exactly the "not ready yet" signal the retry loop below wants.
local_gateway_ready() {
  (exec 3<>"/dev/tcp/127.0.0.1/${LOCAL_GATEWAY_PORT}") 2>/dev/null
}

# Cleanup for both owned resources: the forward process (only when this run started
# it) and its log. Installed as an EXIT trap so every way out -- bru's own exit code,
# errexit, Ctrl-C -- takes the same path and leaves no orphaned kubectl behind.
stop_local_gateway_forward() {
  if [[ -n "$forward_pid" ]]; then
    kill "$forward_pid" 2>/dev/null || true
    wait "$forward_pid" 2>/dev/null || true
    forward_pid=""
  fi
  if [[ -n "$forward_log" ]]; then
    rm -f "$forward_log"
    forward_log=""
  fi
}

trap stop_local_gateway_forward EXIT

# Starts `kubectl port-forward` on the cluster-local gateway and waits for the port to
# accept (~15s: long enough for a cold apiserver round-trip, short enough not to
# hang). Returns 1 with kubectl's own message printed when it cannot come up -- the
# caller warns and continues rather than failing the run, because the external cases
# still assert and the exit code is what reflects reality.
start_local_gateway_forward() {
  local attempts=0
  local line

  forward_log="$(mktemp "${TMPDIR:-/tmp}/bruno-matrix-forward.XXXXXX")"
  print_status "starting the cluster-local gateway forward: svc/${LOCAL_GATEWAY_SERVICE} -n ${LOCAL_GATEWAY_NAMESPACE} ${LOCAL_GATEWAY_PORT}:${LOCAL_GATEWAY_SERVICE_PORT}"
  kubectl port-forward --namespace "$LOCAL_GATEWAY_NAMESPACE" "svc/${LOCAL_GATEWAY_SERVICE}" \
    "${LOCAL_GATEWAY_PORT}:${LOCAL_GATEWAY_SERVICE_PORT}" >"$forward_log" 2>&1 &
  forward_pid=$!

  # One pause before the first probe. kubectl needs a moment to bind, and a listener
  # that is already there belongs to someone else's forward: probing first would let
  # this run mistake it for its own. A port already bound makes kubectl exit instead,
  # which the liveness check below catches and reports with kubectl's own bind error.
  sleep 0.5
  while [[ "$attempts" -lt 56 ]]; do
    if ! kill -0 "$forward_pid" 2>/dev/null; then
      break
    fi
    if local_gateway_ready; then
      print_status "local-gateway forward ready: ${LOCAL_GATEWAY_URL} (kubectl pid ${forward_pid})"
      return 0
    fi
    sleep 0.25
    attempts=$((attempts + 1))
  done

  print_warning "the cluster-local gateway forward did not come up; kubectl said:"
  while IFS= read -r line; do
    printf '    %s\n' "$line"
  done <"$forward_log"
  stop_local_gateway_forward
  return 1
}

# Mints one token through authentik-test-token (the repo's only minting
# implementation) and assigns it to the named shell variable. That script prints
# the token on stdout and everything else on stderr, so plain command substitution
# is the whole interface -- and a failure must not be mistaken for an empty token,
# which is why it is checked here rather than only at the HTTP layer.
mint_into() {
  local var="$1"
  local entry="$2"
  shift 2
  local token

  print_status "minting ${var}: --entry ${entry}${*:+ $*}"
  if ! token="$(authentik-test-token --entry "$entry" --authentik-url "$authentik_url" "$@")"; then
    die "minting ${var} for '${entry}' failed (see the message above). Prerequisites: the miura-auth Terraform module applied on the '${ENV_NAME}' cluster, so the Authentik providers '${ENTRY_FIXTURE}'/'${ENTRY_WRONG_AUDIENCE}' and their Vault KV entries under miura-auth/ exist; and an active Vault context (VAULT_ADDR/VAULT_TOKEN) that can read them."
  fi
  printf -v "$var" '%s' "$token"
}

# Prints the status each request is expected to answer with, so a failing run can
# be read without opening the collection's README.
print_matrix() {
  local http_jwt_expect="200  (authToken: audience, groups claim and fixture:read)"
  if [[ -z "$auth_token" ]]; then
    http_jwt_expect="403  (authToken is empty: the unauthenticated case)"
  fi

  echo ""
  print_status "expected matrix for environment '${ENV_NAME}' (${COLLECTION_DIR}):"
  printf '  %-24s %s\n' "minimal" "200  (no auth at all)"
  printf '  %-24s %s\n' "http-jwt" "${http_jwt_expect}"
  printf '  %-24s %s\n' "http-jwt-no-scope" "403  (authTokenNoScope: no fixture:read scope)"
  printf '  %-24s %s\n' "http-jwt-no-groups" "403  (authTokenNoGroups: no groups claim)"
  printf '  %-24s %s\n' "http-jwt-wrong-audience" "401  (authTokenWrongAudience: audience not accepted)"
  echo ""
  print_warning "${CLUSTER_LOCAL_FIXTURES} answer 204 but are cluster-local (Visibility ClusterLocal, no external VirtualService by design), so they are reached through internalUrl -- normally the knative-local-gateway forward this script starts for the run. The JWT and minimal cases route externally and never need it; see the collection README."
  echo ""
}

# Returns the seeded value for a variable the private environment file overrides,
# or 1 for every other variable (whose committed value is copied through as-is).
seeded_value() {
  case "$1" in
  authentikUrl) printf '%s' "$authentik_url" ;;
  authToken) printf '%s' "$auth_token" ;;
  authTokenNoScope) printf '%s' "$auth_token_no_scope" ;;
  authTokenNoGroups) printf '%s' "$auth_token_no_groups" ;;
  authTokenWrongAudience) printf '%s' "$auth_token_wrong_audience" ;;
  *) return 1 ;;
  esac
}

# Writes environments/<name>-private.bru: the committed environment's variables,
# with authentikUrl and the four token values seeded. Bruno layers a
# `<env>-private.bru` over the committed `<env>.bru`, which is the only reliable
# way to hand the GUI fresh tokens on every platform -- an --env/--env-var pair is
# a CLI-only mechanism. The file is gitignored and re-seeded on every run by
# design, because the tokens it carries are short-lived.
write_private_env() {
  local committed="$1"
  local target="$2"
  local line key seeded

  {
    echo "# Machine-managed by bruno-matrix --gui; re-seeded on every run."
    echo "# Safe to overwrite: the token values are mint-fresh, and this file is gitignored."
    while IFS= read -r line || [[ -n "$line" ]]; do
      if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*):[[:space:]]*(.*)$ ]]; then
        key="${BASH_REMATCH[1]}"
        if seeded="$(seeded_value "$key")"; then
          printf '  %s:%s\n' "$key" "${seeded:+ $seeded}"
          continue
        fi
      fi
      printf '%s\n' "$line"
    done <"$committed"
  } >"$target"
}

# Opens the GUI. No request is run here: the seeded private file above is what makes
# every request in the collection ready to send by hand.
launch_gui() {
  print_warning "the GUI cannot be handed an environment or token values: select the '${ENV_NAME}' environment in the GUI's environment selector (it reads environments/${ENV_NAME}.bru layered with environments/${ENV_NAME}-private.bru), and select the collection manually if it did not open by itself."

  case "$(uname -s)" in
  Darwin)
    if open -a Bruno "$COLLECTION_DIR" 2>/dev/null; then
      print_status "opened Bruno on ${COLLECTION_DIR}"
      return 0
    fi
    # The cask's open-document handler does not take a directory on every version,
    # so the fallback is a bare launch plus the manual-selection caveat above.
    if open -a Bruno 2>/dev/null; then
      print_warning "opened Bruno without a collection; pick ${COLLECTION_DIR} with Open Collection"
      return 0
    fi
    die "could not launch Bruno: install the desktop app (Homebrew cask 'bruno'), or run this script without --gui"
    ;;
  *)
    if command -v bruno >/dev/null 2>&1; then
      bruno "$COLLECTION_DIR" >/dev/null 2>&1 &
      print_status "launched the Bruno GUI (pid $!) on ${COLLECTION_DIR}"
      return 0
    fi
    die "no Bruno GUI found on PATH: install pkgs.bruno (NixOS desktops; the macOS GUI is the Homebrew cask 'bruno'), or run this script without --gui. The CLI is pkgs.bruno-cli and is not a GUI."
    ;;
  esac
}

if [[ -z "$ENV_NAME" ]]; then
  print_error "--env is required (the Bruno environment name, e.g. staging)"
  echo "Use -h or --help for usage information"
  exit 2
fi
# The name is used to build two file paths, so it is kept to a filename.
if [[ ! "$ENV_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  print_error "--env '${ENV_NAME}' is not a usable environment name (A to Z, digits, dot, underscore and dash only)"
  exit 2
fi

require_monorepo
readonly COLLECTION_DIR="${PERSONAL_MONOREPO_LOCATION}/${COLLECTION_SUBPATH}"
readonly ENV_FILE="${COLLECTION_DIR}/environments/${ENV_NAME}.bru"
readonly PRIVATE_ENV_FILE="${COLLECTION_DIR}/environments/${ENV_NAME}-private.bru"

if [[ ! -d "$COLLECTION_DIR" ]]; then
  die "no Bruno collection at ${COLLECTION_DIR}: PERSONAL_MONOREPO_LOCATION ('${PERSONAL_MONOREPO_LOCATION}') does not look like this monorepo"
fi
if [[ ! -f "$ENV_FILE" ]]; then
  die "no environment named '${ENV_NAME}': expected ${ENV_FILE}. The environment name is the cluster key; environments/ must hold one <name>.bru per cluster."
fi

# authentikUrl is part of the environment contract (every environment file declares
# the same variable set), and it is what makes minting work without a flag. An
# environment that predates it is reported as a missing variable to add, not as a
# silently empty URL.
if ! env_value="$(env_file_value authentikUrl "$ENV_FILE")"; then
  die "${ENV_FILE} does not declare authentikUrl: add 'authentikUrl: <authentik base url>' to its vars block (every environment file declares the same variable set -- see the collection README, 'Configuration contract'), or pass --authentik-url"
fi
if [[ -z "$AUTHENTIK_URL" ]]; then
  AUTHENTIK_URL="$env_value"
fi
if [[ -z "$AUTHENTIK_URL" ]]; then
  die "${ENV_FILE} has an empty authentikUrl: fill it in for this environment, or pass --authentik-url <url>"
fi
# A trailing slash would double up in the token endpoint path.
authentik_url="${AUTHENTIK_URL%/}"

base_url="$(env_file_value baseUrl "$ENV_FILE")" || base_url=""
# internalUrl is the internal entry point the three cluster-local fixtures use; empty
# is the convention that makes it this script's job (see the constants above). A
# missing declaration reads the same as an empty one.
internal_url="$(env_file_value internalUrl "$ENV_FILE")" || internal_url=""

print_status "environment: ${ENV_NAME} (${ENV_FILE})"
print_status "authentik: ${authentik_url}"
print_status "baseUrl: ${base_url:-<empty: fill it in locally and/or port-forward>}"
if [[ -z "$base_url" ]]; then
  print_warning "baseUrl is empty in ${ENV_FILE}, so every request routed through it would fail at the transport layer; that is expected for 'local' until a port-forward (or another endpoint) is named there"
fi
if [[ -z "$internal_url" ]]; then
  print_status "internalUrl: <empty: this run forwards svc/${LOCAL_GATEWAY_SERVICE} -n ${LOCAL_GATEWAY_NAMESPACE} and injects ${LOCAL_GATEWAY_URL}>"
else
  print_status "internalUrl: ${internal_url} (set: used as-is, this run forwards nothing)"
fi

auth_token=""
auth_token_no_scope=""
auth_token_no_groups=""
auth_token_wrong_audience=""

if [[ "$NO_MINT" == true ]]; then
  # --no-mint is for tokens managed by hand: reuse whatever the private environment
  # already carries. An empty value is not an error -- it is the collection's own
  # "skip this assertion" convention -- but it is worth saying out loud.
  print_status "--no-mint: reusing token values from ${PRIVATE_ENV_FILE}"
  if [[ -f "$PRIVATE_ENV_FILE" ]]; then
    auth_token="$(env_file_value authToken "$PRIVATE_ENV_FILE")" || auth_token=""
    auth_token_no_scope="$(env_file_value authTokenNoScope "$PRIVATE_ENV_FILE")" || auth_token_no_scope=""
    auth_token_no_groups="$(env_file_value authTokenNoGroups "$PRIVATE_ENV_FILE")" || auth_token_no_groups=""
    auth_token_wrong_audience="$(env_file_value authTokenWrongAudience "$PRIVATE_ENV_FILE")" || auth_token_wrong_audience=""
  else
    print_warning "${PRIVATE_ENV_FILE} does not exist, so every token is empty"
  fi
  for token_variable in "${TOKEN_VARIABLES[@]}"; do
    if [[ -z "${!token_variable}" ]]; then
      print_warning "no value for ${token_variable}: its request skips its assertion (an empty authToken is the unauthenticated case)"
    fi
  done
else
  require_tool authentik-test-token "run inside the nix/scripts devShell (nix develop nix/scripts) or install the script (pkgs.ahilt-scripts.authentik-test-token) -- it owns the minting contract"
  mint_into auth_token "$ENTRY_FIXTURE" --scopes "$SCOPES_FIXTURE_ALL"
  # No --scopes here on purpose: the entry's default_scopes in Vault are what make
  # this the "valid token, missing the required scope" case.
  mint_into auth_token_no_scope "$ENTRY_FIXTURE"
  mint_into auth_token_no_groups "$ENTRY_FIXTURE" --scopes "$SCOPES_FIXTURE_ONLY"
  mint_into auth_token_wrong_audience "$ENTRY_WRONG_AUDIENCE"
fi

if [[ "$GUI" == true ]]; then
  if [[ -z "$internal_url" ]]; then
    print_warning "internalUrl is empty in ${ENV_FILE}: a GUI run cannot use the forward this script starts, so fill internalUrl in ${PRIVATE_ENV_FILE} (e.g. ${LOCAL_GATEWAY_URL} with a port-forward of your own kept running) before sending ${CLUSTER_LOCAL_FIXTURES}"
  fi
  write_private_env "$ENV_FILE" "$PRIVATE_ENV_FILE"
  print_status "seeded ${PRIVATE_ENV_FILE} with ${#TOKEN_VARIABLES[@]} token values (gitignored; regenerated on every run)"
  launch_gui
  exit 0
fi

print_matrix

require_tool bru "install the Bruno CLI (pkgs.bruno-cli) -- it is what the 'personal-development' role installs, and what runs the collection headlessly"
if [[ -f "$PRIVATE_ENV_FILE" ]]; then
  print_warning "${PRIVATE_ENV_FILE} exists but is not used for this run: the four tokens are passed as --env-var values instead, so a stale token in it cannot be picked up"
fi

# The four tokens always go in as --env-var values; internalUrl joins them only when
# this run owns the forward. On a failed start it is deliberately left unset rather
# than pointed at the loopback port: whatever else holds 8081 must not silently
# receive these requests.
bru_env_vars=(
  --env-var "authToken=${auth_token}"
  --env-var "authTokenNoScope=${auth_token_no_scope}"
  --env-var "authTokenNoGroups=${auth_token_no_groups}"
  --env-var "authTokenWrongAudience=${auth_token_wrong_audience}"
)
if [[ -z "$internal_url" ]]; then
  if command -v kubectl >/dev/null 2>&1; then
    if start_local_gateway_forward; then
      bru_env_vars+=(--env-var "internalUrl=${LOCAL_GATEWAY_URL}")
    else
      print_warning "continuing without the forward: ${CLUSTER_LOCAL_FIXTURES} will fail for this run (internalUrl is left unset rather than pointing at whatever else holds ${LOCAL_GATEWAY_PORT}), while the external cases still assert -- the exit code is what reflects reality. If the message above was a bind failure, stop the forward that holds the port or set internalUrl in ${ENV_FILE} to an endpoint you provide."
    fi
  else
    print_warning "'kubectl' is not on PATH, so the cluster-local gateway cannot be forwarded: ${CLUSTER_LOCAL_FIXTURES} will fail for this run, while the external cases still assert. Install kubectl and point KUBECONFIG at the target cluster, or set internalUrl in ${ENV_FILE} to an endpoint you provide."
  fi
fi

print_status "running: bru run --env ${ENV_NAME} (from ${COLLECTION_DIR})"
bru_rc=0
(
  cd "$COLLECTION_DIR" || exit 1
  exec bru run --env "$ENV_NAME" "${bru_env_vars[@]}"
) || bru_rc=$?

if [[ "$bru_rc" -ne 0 ]]; then
  print_error "bru run exited ${bru_rc}: at least one request's assertion failed (compare against the expected matrix above)"
  exit "$bru_rc"
fi
print_status "bru run passed: every request answered as the matrix above expects"
print_status "tokens are short-lived and unprinted on purpose; re-run this script rather than reusing them"
