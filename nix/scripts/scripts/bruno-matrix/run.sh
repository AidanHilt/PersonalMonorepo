#!/bin/bash

#include printing-and-output
#include args-and-help
#include env-checks

set -euo pipefail

# Mints every token the miura Bruno collection needs -- all eight, in one command
# -- and then either runs the collection headlessly (`bru run`) or seeds the
# gitignored private environment file and opens the GUI.
#
# It also owns the one hop the collection cannot do without: the cluster-local
# fixtures are reached through `internalUrl`, and an empty internalUrl in the
# environment file makes provisioning it this script's job (exec-bridged forward,
# probe, inject, trap-clean -- see the constants below).
#
# Minting itself is deliberately not implemented here: authentik-test-token owns
# that contract (OAuth2 client credentials read out of Vault KV), and this script
# only knows which mints the collection's token variables want. The entry names
# below are test-artifact names owned by the miura-auth Terraform module -- change
# them there first, not here: the no-manifest fixtures are hand-listed in
#   nix/terraform/modules/miura-auth/data.yaml
# and `jwt-hello-fixture` is derived from the audience declared in
#   functions/jwt-hello/miura.yaml
# `http-jwt-fixture` serves the four tokens of the user-authored http-jwt fixture,
# `jwt-hello-fixture` the four of the repository-declared jwt-hello Function (its
# audience, in functions/jwt-hello/miura.yaml), and the same wrong-audience
# provider answers for both 401 cases.
readonly ENTRY_FIXTURE="http-jwt-fixture"
readonly ENTRY_FIXTURE_JWT_HELLO="jwt-hello-fixture"
readonly ENTRY_WRONG_AUDIENCE="http-jwt-wrong"

# The eight mints, one per token variable (see the collection's README, "What each
# request asserts"). The first four belong to http-jwt, the second four to
# jwt-hello -- same shape, different audience:
#   authToken                       fixture entry, openid profile fixture:read -> 200
#   authTokenNoScope                fixture entry, its Vault default_scopes  -> 403
#   authTokenNoGroups               fixture entry, fixture:read only         -> 403
#   authTokenWrongAudience          wrong entry, its default_scopes          -> 401
#   authTokenJwtHello               jwt-hello entry, the same three scopes   -> 200
#   authTokenJwtHelloNoScope        jwt-hello entry, its default_scopes      -> 403
#   authTokenJwtHelloNoGroups       jwt-hello entry, fixture:read only       -> 403
#   authTokenJwtHelloWrongAudience  wrong entry, its default_scopes          -> 401
# `openid` keeps it an OIDC token, `profile` is what puts a `groups` claim in it,
# and `fixture:read` is the scope both JWT Functions require.
readonly SCOPES_FIXTURE_ALL="openid profile fixture:read"
readonly SCOPES_FIXTURE_ONLY="fixture:read"

# The collection lives next to the operator it tests, so its path is resolved from
# the monorepo root rather than from wherever this script was invoked.
readonly COLLECTION_SUBPATH="kubernetes/operators/operators/miura/test/api"
readonly TOKEN_VARIABLES=(authToken authTokenNoScope authTokenNoGroups authTokenWrongAudience
  authTokenJwtHello authTokenJwtHelloNoScope authTokenJwtHelloNoGroups authTokenJwtHelloWrongAudience)

# The cluster-local fixtures can never answer through an external load balancer:
# their Knative Service is `Visibility: ClusterLocal`, so net-istio publishes no
# external VirtualService for it by design. The internal entry point is the
# knative-local-gateway Service in istio-system (ports 80 and 443; its Gateway listens
# on 8081 with `hosts: *` and selects the shared edge pods), so the bridge below IS
# the "internal network" as far as a laptop is concerned -- and this script owns its
# lifecycle: an empty internalUrl in the environment file means "provision it",
# which is start the bridge, wait for the port, inject the loopback URL into the
# run, and kill it on exit (a trap, so Ctrl-C and an exiting `bru` both clean up).
# A set internalUrl is used as-is and nothing is managed. The JWT and minimal cases
# route externally and never need the bridge at all.
readonly LOCAL_GATEWAY_SERVICE="knative-local-gateway"
readonly LOCAL_GATEWAY_NAMESPACE="istio-system"
# 8081 is both the local listener and the port the bridge dials, but for two different
# reasons: locally it is what internalUrl names, remotely it is the envoy LISTENER the
# Gateway binds -- never a Service port. 2026-12-08 live check: the Service declares
# only 80/TCP and 443/TCP (`kubectl get svc -n istio-system knative-local-gateway`),
# while its endpoint (an edge pod) answers 8081, so the remote side is resolved from
# the Service's EndpointSlice at start-up, by port name (the constant below) rather than
# declared here (an earlier
# `8081:8081` port-forward spec answered `error: Service knative-local-gateway does
# not have a service port 8081` for exactly that reason).
readonly LOCAL_GATEWAY_PORT="8081"
# The container that serves the edge's envoy listeners (the gateway chart's container),
# resolved against the endpoint's pod and refused if absent.
readonly LOCAL_GATEWAY_CONTAINER="istio-proxy"
# The Service-port name that maps to the plaintext envoy listener (Knative's stable
# naming; 443/https maps to 8444 by the same convention). EndpointSlice port order is
# not the Service's -- on the 2026-12-08 staging cluster the single slice lists https
# first -- so the port is chosen by name, not by position.
readonly LOCAL_GATEWAY_PORT_NAME="http2"
readonly LOCAL_GATEWAY_URL="http://127.0.0.1:${LOCAL_GATEWAY_PORT}"
readonly CLUSTER_LOCAL_FIXTURES="schedule, events, events-and-schedule, events-sink and cron-sink"

# Owned-bridge state, read by the EXIT trap below.
forward_pid=""
forward_log=""

ENV_NAME=""
AUTHENTIK_URL="${AUTHENTIK_URL:-}"
GUI=false
NO_MINT=false

args_description "Mints all eight Authentik fixture tokens the miura Bruno collection needs and runs the collection against one environment, or seeds the private environment file for the GUI. The environment name doubles as the cluster key (staging = staging-cluster); every value it needs comes from that committed environments/<name>.bru file, so the collection itself stays credential-free."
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

# Probes the bridge's local listener. bash's own /dev/tcp is the whole client -- no curl or nc
# dependency added -- and a refused connection is just a failed redirection, i.e.
# exactly the "not ready yet" signal the retry loop below wants.
local_gateway_ready() {
  (exec 3<>"/dev/tcp/127.0.0.1/${LOCAL_GATEWAY_PORT}") 2>/dev/null
}

# Cleanup for both owned resources: the bridge process (only when this run started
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

# Starts the exec-bridged forward to the cluster-local gateway and waits for the port
# to accept (~15s: long enough for a cold apiserver round-trip, short enough not to
# hang). Returns 1 with the failed step's own message printed when it cannot come up --
# the caller warns and continues rather than failing the run, because the external cases
# still assert and the exit code is what reflects reality.
#
# The transport is an exec bridge, not `kubectl port-forward`, and the difference is
# what the edge's authorization layer sees (live, staging, 2026-12-08): a port-forward is
# served by containerd, which makes the terminating connection inside the edge pod's own
# network namespace, so envoy's accepted socket peer is 127.0.0.1 (observed in the pod's
# TCP table during an active forward: 127.0.0.1:33678 -> 127.0.0.1:8081). No ALLOW tier of
# the deny-by-default edge admits a loopback source, so all cluster-local fixtures
# answered `403 RBAC: access denied`. The bridge dials the endpoint's pod IP from inside
# the pod instead: socat listens on the loopback port bruno already uses, and hands each
# accepted connection to `kubectl exec -i ... nc <podIP> <port>`, whose source is the
# pod's own address -- the pod-CIDR tier admits that (204). No loopback tier was added to
# the edge policy instead: a port-forward bypasses envoy's authorization layer by
# construction (anyone with pods/portforward can dial any pod directly, whatever the
# policy says), so the bridge changes nothing adversarially and the policy keeps its
# tiers.
start_local_gateway_forward() {
  local attempts=0
  local line ready
  local slices containers slice_ports
  local endpoint_ip=""
  local endpoint_port=""
  local endpoint_pod=""

  if ! command -v socat >/dev/null 2>&1; then
    print_warning "'socat' is not on PATH, so the cluster-local gateway cannot be bridged: ${CLUSTER_LOCAL_FIXTURES} will fail for this run, while the external cases still assert. Install socat, or set internalUrl in ${ENV_FILE} to an endpoint you provide."
    return 1
  fi

  # The dial target: the first ready endpoint of the Service's EndpointSlice, and the
  # slice port named `$LOCAL_GATEWAY_PORT_NAME` (resolved in its own step below).
  # EndpointSlice rather than the deprecated v1 Endpoints API (a 1.33+ apiserver keeps
  # slices authoritative), and the port comes from the slice because the endpoint listens
  # on 8081 while the Service's 80 is only a mapping onto it. Readiness is printed as
  # text and filtered here rather than with a jsonpath filter expression, which has no
  # reliable form for a boolean field.
  if ! slices="$(kubectl get endpointslice --namespace "$LOCAL_GATEWAY_NAMESPACE" \
    -l "kubernetes.io/service-name=${LOCAL_GATEWAY_SERVICE}" \
    -o jsonpath='{range .items[*]}{range .endpoints[*]}{.conditions.ready}{"|"}{.addresses[0]}{"\n"}{end}{end}')"; then
    print_warning "could not read the EndpointSlice of svc/${LOCAL_GATEWAY_SERVICE} -n ${LOCAL_GATEWAY_NAMESPACE} (kubectl's own message above), so there is nothing to bridge: ${CLUSTER_LOCAL_FIXTURES} will fail for this run."
    return 1
  fi
  while IFS= read -r line; do
    ready="${line%%|*}"
    # The bare current-node form `{.}` prints nothing in kubectl's jsonpath
    # (2026-12-08: `{range .addresses[*]}{.}` produced an empty field), so the
    # address is indexed instead. Dual-stack endpoints would offer more addresses,
    # but the pod tier the edge allows matches the node's v4 pod IP -- the first
    # entry is the right dial target.
    endpoint_ip="${line#*|}"
    if [[ "$ready" == "true" && -n "$endpoint_ip" ]]; then
      break
    fi
    endpoint_ip=""
  done <<<"$slices"
  if [[ -z "$endpoint_ip" ]]; then
    print_warning "svc/${LOCAL_GATEWAY_SERVICE} -n ${LOCAL_GATEWAY_NAMESPACE} has no ready endpoint to bridge to, so ${CLUSTER_LOCAL_FIXTURES} will fail for this run (internalUrl is left unset rather than pointed at whatever else holds ${LOCAL_GATEWAY_PORT})."
    return 1
  fi
  # The dial port: the EndpointSlice port whose name is the Service's plaintext port
  # name. Slices carry the full port list but in no particular order (the 2026-12-08
  # staging slice lists https/8444 before http2/8081), so position is meaningless; the
  # name is the stable handle. Printed text and filtered here rather than with a
  # jsonpath filter, matching the endpoint loop above.
  if ! slice_ports="$(kubectl get endpointslice --namespace "$LOCAL_GATEWAY_NAMESPACE" \
    -l "kubernetes.io/service-name=${LOCAL_GATEWAY_SERVICE}" \
    -o jsonpath='{range .items[*]}{range .ports[*]}{.name}{"|"}{.port}{"\n"}{end}{end}')"; then
    print_warning "could not read the EndpointSlice ports of svc/${LOCAL_GATEWAY_SERVICE} -n ${LOCAL_GATEWAY_NAMESPACE} (kubectl's own message above), so there is nothing to bridge: ${CLUSTER_LOCAL_FIXTURES} will fail for this run (internalUrl is left unset rather than pointed at whatever else holds ${LOCAL_GATEWAY_PORT})."
    return 1
  fi
  endpoint_port=""
  while IFS= read -r line; do
    if [[ "${line%%|*}" == "$LOCAL_GATEWAY_PORT_NAME" ]]; then
      endpoint_port="${line#*|}"
      break
    fi
  done <<<"$slice_ports"
  if [[ -z "$endpoint_port" ]]; then
    print_warning "the EndpointSlice of svc/${LOCAL_GATEWAY_SERVICE} -n ${LOCAL_GATEWAY_NAMESPACE} carries no '${LOCAL_GATEWAY_PORT_NAME}' port to dial, so there is nothing to bridge to: ${CLUSTER_LOCAL_FIXTURES} will fail for this run (internalUrl is left unset rather than pointed at whatever else holds ${LOCAL_GATEWAY_PORT})."
    return 1
  fi
  # The bridge execs into the pod, so it is resolved from the endpoint's IP (the pod
  # that carries it) rather than guessed from a label: only this pod is the address the
  # edge admitted.
  if ! endpoint_pod="$(kubectl get pod --namespace "$LOCAL_GATEWAY_NAMESPACE" \
    --field-selector "status.podIP=${endpoint_ip}" -o jsonpath='{.items[0].metadata.name}')" || [[ -z "$endpoint_pod" ]]; then
    print_warning "no pod in ${LOCAL_GATEWAY_NAMESPACE} carries the gateway endpoint's IP ${endpoint_ip}, so there is nothing to exec into: ${CLUSTER_LOCAL_FIXTURES} will fail for this run."
    return 1
  fi
  # The container is checked by name before exec'ing, because the wrong container would
  # fail per connection instead of once, here, with a readable reason.
  containers="$(kubectl get pod --namespace "$LOCAL_GATEWAY_NAMESPACE" "$endpoint_pod" \
    -o jsonpath='{.spec.containers[*].name}')" || containers=""
  if [[ " ${containers} " != *" ${LOCAL_GATEWAY_CONTAINER} "* ]]; then
    print_warning "pod ${endpoint_pod} (the ${LOCAL_GATEWAY_SERVICE} endpoint at ${endpoint_ip}) has no '${LOCAL_GATEWAY_CONTAINER}' container, only: ${containers:-<none>}; there is nothing to bridge through, so ${CLUSTER_LOCAL_FIXTURES} will fail for this run."
    return 1
  fi

  forward_log="$(mktemp "${TMPDIR:-/tmp}/bruno-matrix-forward.XXXXXX")"
  print_status "bridging the cluster-local gateway: ${LOCAL_GATEWAY_URL} -> kubectl exec -n ${LOCAL_GATEWAY_NAMESPACE} ${endpoint_pod} -c ${LOCAL_GATEWAY_CONTAINER} -- nc ${endpoint_ip} ${endpoint_port}"
  # `EXEC` (not `EXECUTE`, no `pty`) hands the accepted socket to the child's
  # stdin/stdout, and that two-way pipe through `kubectl exec -i` is the whole bridge.
  # `fork` gives every connection its own exec child so concurrent requests do not share
  # one; `reuseaddr` keeps a re-run from tripping over the previous run's TIME_WAIT. The
  # dial target is the endpoint's pod IP, never `localhost` inside the pod's netns -- a
  # loopback source is exactly what the edge denies. Killing socat closes the pipe, the
  # remote `nc` sees EOF and the exec child exits, so the trap below leaves no orphaned
  # kubectl behind.
  socat "TCP-LISTEN:${LOCAL_GATEWAY_PORT},fork,reuseaddr" \
    "EXEC:kubectl exec -i -n ${LOCAL_GATEWAY_NAMESPACE} ${endpoint_pod} -c ${LOCAL_GATEWAY_CONTAINER} -- nc ${endpoint_ip} ${endpoint_port}" \
    >"$forward_log" 2>&1 &
  forward_pid=$!

  # One pause before the first probe. socat needs a moment to bind, and a listener that
  # is already there belongs to someone else's forward: probing first would let this run
  # mistake it for its own. A port already bound makes socat exit instead, which the
  # liveness check below catches and reports with socat's own bind error.
  sleep 0.5
  while [[ "$attempts" -lt 56 ]]; do
    if ! kill -0 "$forward_pid" 2>/dev/null; then
      break
    fi
    if local_gateway_ready; then
      print_status "local-gateway bridge ready: ${LOCAL_GATEWAY_URL} (socat pid ${forward_pid})"
      return 0
    fi
    sleep 0.25
    attempts=$((attempts + 1))
  done

  print_warning "the cluster-local gateway bridge did not come up; socat said:"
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
    die "minting ${var} for '${entry}' failed (see the message above). Prerequisites: the miura-auth Terraform module applied on the '${ENV_NAME}' cluster, so the Authentik providers '${ENTRY_FIXTURE}', '${ENTRY_FIXTURE_JWT_HELLO}' and '${ENTRY_WRONG_AUDIENCE}' and their Vault KV entries under miura-auth/ exist; and an active Vault context (VAULT_ADDR/VAULT_TOKEN) that can read them."
  fi
  printf -v "$var" '%s' "$token"
}

# Prints the status each request is expected to answer with, so a failing run can
# be read without opening the collection's README.
print_matrix() {
  local http_jwt_expect="200  (authToken: audience, groups claim and fixture:read)"
  local jwt_hello_expect="200  (authTokenJwtHello: audience, groups claim and fixture:read)"
  if [[ -z "$auth_token" ]]; then
    http_jwt_expect="403  (authToken is empty: the unauthenticated case)"
  fi
  if [[ -z "$auth_token_jwt_hello" ]]; then
    jwt_hello_expect="403  (authTokenJwtHello is empty: the unauthenticated case)"
  fi

  echo ""
  print_status "expected matrix for environment '${ENV_NAME}' (${COLLECTION_DIR}):"
  printf '  %-30s %s\n' "minimal" "200  (no auth at all)"
  printf '  %-30s %s\n' "hello" "200  (funcrepo-generated; body is 'hello from miura')"
  printf '  %-30s %s\n' "override" "200  (funcrepo-generated; body is 'hello from miura')"
  printf '  %-30s %s\n' "hola" "200  (funcrepo-generated, derived host; body is 'hello from miura')"
  printf '  %-30s %s\n' "http-jwt" "${http_jwt_expect}"
  printf '  %-30s %s\n' "http-jwt-no-scope" "403  (authTokenNoScope: no fixture:read scope)"
  printf '  %-30s %s\n' "http-jwt-no-groups" "403  (authTokenNoGroups: no groups claim)"
  printf '  %-30s %s\n' "http-jwt-wrong-audience" "401  (authTokenWrongAudience: audience not accepted)"
  printf '  %-30s %s\n' "jwt-hello" "${jwt_hello_expect}"
  printf '  %-30s %s\n' "jwt-hello-no-scope" "403  (authTokenJwtHelloNoScope: no fixture:read scope)"
  printf '  %-30s %s\n' "jwt-hello-no-groups" "403  (authTokenJwtHelloNoGroups: no groups claim)"
  printf '  %-30s %s\n' "jwt-hello-wrong-audience" "401  (authTokenJwtHelloWrongAudience: audience not accepted)"
  printf '  %-30s %s\n' "schedule" "204  (cluster-local: through internalUrl)"
  printf '  %-30s %s\n' "events" "204  (cluster-local: through internalUrl)"
  printf '  %-30s %s\n' "events-and-schedule" "204  (cluster-local: through internalUrl)"
  printf '  %-30s %s\n' "events-sink" "204  (funcrepo-generated, cluster-local: through internalUrl)"
  printf '  %-30s %s\n' "cron-sink" "204  (funcrepo-generated, cluster-local: through internalUrl)"
  echo ""
  print_warning "${CLUSTER_LOCAL_FIXTURES} answer 204 but are cluster-local (Visibility ClusterLocal, no external VirtualService by design), so they are reached through internalUrl -- normally the exec-bridged forward this script starts for the run. The plain HTTP and JWT cases route externally and never need it; see the collection README."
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
  authTokenJwtHello) printf '%s' "$auth_token_jwt_hello" ;;
  authTokenJwtHelloNoScope) printf '%s' "$auth_token_jwt_hello_no_scope" ;;
  authTokenJwtHelloNoGroups) printf '%s' "$auth_token_jwt_hello_no_groups" ;;
  authTokenJwtHelloWrongAudience) printf '%s' "$auth_token_jwt_hello_wrong_audience" ;;
  *) return 1 ;;
  esac
}

# Writes environments/<name>-private.bru: the committed environment's variables,
# with authentikUrl and the token values seeded. Bruno layers a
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
# internalUrl is the internal entry point the cluster-local fixtures use; empty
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
  print_status "internalUrl: <empty: this run bridges svc/${LOCAL_GATEWAY_SERVICE} -n ${LOCAL_GATEWAY_NAMESPACE} and injects ${LOCAL_GATEWAY_URL}>"
else
  print_status "internalUrl: ${internal_url} (set: used as-is, this run bridges nothing)"
fi

auth_token=""
auth_token_no_scope=""
auth_token_no_groups=""
auth_token_wrong_audience=""
auth_token_jwt_hello=""
auth_token_jwt_hello_no_scope=""
auth_token_jwt_hello_no_groups=""
auth_token_jwt_hello_wrong_audience=""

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
    auth_token_jwt_hello="$(env_file_value authTokenJwtHello "$PRIVATE_ENV_FILE")" || auth_token_jwt_hello=""
    auth_token_jwt_hello_no_scope="$(env_file_value authTokenJwtHelloNoScope "$PRIVATE_ENV_FILE")" || auth_token_jwt_hello_no_scope=""
    auth_token_jwt_hello_no_groups="$(env_file_value authTokenJwtHelloNoGroups "$PRIVATE_ENV_FILE")" || auth_token_jwt_hello_no_groups=""
    auth_token_jwt_hello_wrong_audience="$(env_file_value authTokenJwtHelloWrongAudience "$PRIVATE_ENV_FILE")" || auth_token_jwt_hello_wrong_audience=""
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
  # The same four claim sets again, for the repository-declared jwt-hello Function:
  # its audience is `jwt-hello-fixture` (functions/jwt-hello/miura.yaml), and the
  # 401 case reuses the same wrong-audience provider as http-jwt's.
  mint_into auth_token_jwt_hello "$ENTRY_FIXTURE_JWT_HELLO" --scopes "$SCOPES_FIXTURE_ALL"
  # No --scopes here either: its default_scopes in Vault are the no-scope case.
  mint_into auth_token_jwt_hello_no_scope "$ENTRY_FIXTURE_JWT_HELLO"
  mint_into auth_token_jwt_hello_no_groups "$ENTRY_FIXTURE_JWT_HELLO" --scopes "$SCOPES_FIXTURE_ONLY"
  mint_into auth_token_jwt_hello_wrong_audience "$ENTRY_WRONG_AUDIENCE"
fi

if [[ "$GUI" == true ]]; then
  if [[ -z "$internal_url" ]]; then
    print_warning "internalUrl is empty in ${ENV_FILE}: a GUI run cannot use the bridge this script starts, so fill internalUrl in ${PRIVATE_ENV_FILE} (e.g. ${LOCAL_GATEWAY_URL} with a forward of your own kept running -- the one this script's README documents, since a plain 'kubectl port-forward' no longer passes the edge's authorization) before sending ${CLUSTER_LOCAL_FIXTURES}"
  fi
  write_private_env "$ENV_FILE" "$PRIVATE_ENV_FILE"
  print_status "seeded ${PRIVATE_ENV_FILE} with ${#TOKEN_VARIABLES[@]} token values (gitignored; regenerated on every run)"
  launch_gui
  exit 0
fi

print_matrix

require_tool bru "install the Bruno CLI (pkgs.bruno-cli) -- it is what the 'personal-development' role installs, and what runs the collection headlessly"
if [[ -f "$PRIVATE_ENV_FILE" ]]; then
  print_warning "${PRIVATE_ENV_FILE} exists but is not used for this run: the eight tokens are passed as --env-var values instead, so a stale token in it cannot be picked up"
fi

# The tokens always go in as --env-var values; internalUrl joins them only when
# this run owns the bridge. On a failed start it is deliberately left unset rather
# than pointed at the loopback port: whatever else holds 8081 must not silently
# receive these requests.
bru_env_vars=(
  --env-var "authToken=${auth_token}"
  --env-var "authTokenNoScope=${auth_token_no_scope}"
  --env-var "authTokenNoGroups=${auth_token_no_groups}"
  --env-var "authTokenWrongAudience=${auth_token_wrong_audience}"
  --env-var "authTokenJwtHello=${auth_token_jwt_hello}"
  --env-var "authTokenJwtHelloNoScope=${auth_token_jwt_hello_no_scope}"
  --env-var "authTokenJwtHelloNoGroups=${auth_token_jwt_hello_no_groups}"
  --env-var "authTokenJwtHelloWrongAudience=${auth_token_jwt_hello_wrong_audience}"
)
if [[ -z "$internal_url" ]]; then
  if command -v kubectl >/dev/null 2>&1; then
    if start_local_gateway_forward; then
      bru_env_vars+=(--env-var "internalUrl=${LOCAL_GATEWAY_URL}")
    else
      print_warning "continuing without the bridge: ${CLUSTER_LOCAL_FIXTURES} will fail for this run (internalUrl is left unset rather than pointing at whatever else holds ${LOCAL_GATEWAY_PORT}), while the external cases still assert -- the exit code is what reflects reality. If the message above was a bind failure, stop the listener that holds the port or set internalUrl in ${ENV_FILE} to an endpoint you provide."
    fi
  else
    print_warning "'kubectl' is not on PATH, so the cluster-local gateway cannot be bridged: ${CLUSTER_LOCAL_FIXTURES} will fail for this run, while the external cases still assert. Install kubectl and point KUBECONFIG at the target cluster, or set internalUrl in ${ENV_FILE} to an endpoint you provide."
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
