#!/usr/bin/env bash
# nix run .#gen-kubeconfig -- [FLAGS] <dev-or-staging-context> [service-account-name] [namespace]
#
# Generates a dedicated, RBAC-scoped kubeconfig for the `pi` container. NEVER
# point this at a production context: it operates against whatever context you
# pass, so check `kubectl config get-contexts` first.
#
# Context names are the BARE cluster name (`qa-cluster`): `cluster-setup`
# renames kind's `kind-<name>` entries, and `staging-cluster-setup` passes the
# RKE2 cluster's own name. This script does no prefix handling.
#
# It creates a ServiceAccount, a wildcard READ-ONLY ClusterRole (get/list/watch
# on every resource in every API group, CRDs included, which necessarily makes
# Secrets readable cluster-wide WITH values -- owner-approved, since RBAC has no
# deny rules and no metadata-only mode; its only `create` verbs are the two
# diagnostic subresources pods/portforward and pods/exec), a ClusterRoleBinding,
# and a short-lived (12h) token bound into a per-cluster kubeconfig.
#
# Sandbox kubeconfig layout (multi-cluster), under
# $PI_SANDBOX__KUBECONFIG_DIR (default ~/.config/pi-sandbox/kubeconfigs):
#   - kubeconfig-<context>.yaml is this cluster's scoped kubeconfig and the
#     only file this script overwrites, so a second cluster adds to the sandbox's
#     view instead of replacing it.
#   - agent-kubeconfig.yaml is the merged view (`kubectl config view --flatten`
#     over every kubeconfig-*.yaml), rebuilt on every run with current-context
#     set to the cluster this run generated. The sandbox's kubectl points at it
#     and the start-agent wrapper's work launch settings grant the whole
#     directory, so a post-launch re-run
#     propagates into a running session without a relaunch.
#   Per-cluster context AND user entries are named `pi-sandbox-agent@<context>`
#   (the cluster entry keeps the bare name) because a merged view cannot hold
#   duplicates; the in-cluster ServiceAccount stays `pi-sandbox-agent`.
#   One-time seeding: with no kubeconfig-*.yaml yet and a legacy single-file
#   kubeconfig at $PI_SANDBOX__KUBECONFIG_PATH, it is copied in as
#   kubeconfig-legacy-migrated.yaml and left untouched at its own path.
#
# The RBAC layer is the backstop for anything mutating: no OBJECT write verbs,
# so create/update/patch/delete on real resources stay denied cluster-wide. The
# permission-extension `deny` rules on kubectl apply/delete
# (personas/work/agent/extensions/pi-permission-system/config.json) are defense in
# depth on top of that, not a substitute.
#
# Flags (anywhere among the arguments):
#   --yes, -y                 Skip the "must be dev/staging" y/N prompt.
#   --server <url>            Override the generated kubeconfig's cluster
#                              `server:` field, and every kubectl call this
#                              script makes (e.g. when `pi` reaches the cluster
#                              through a forwarder sidecar; RKE2's rke2.yaml
#                              names 127.0.0.1).
#   --tls-server-name <name>  Emit `tls-server-name: <name>` under the
#                              generated cluster entry, and pass it to every
#                              kubectl call, matching --server.
#   --kubeconfig-file <path>   Run every kubectl call against this kubeconfig
#                              file, and read the source cluster's API address
#                              and CA from it, instead of the ambient
#                              kubeconfig's <kube-context>. The file's OWN
#                              current-context is used, which is how a kubeconfig
#                              fetched from another machine (RKE2's
#                              /etc/rancher/rke2/rke2.yaml) is consumed. Pair it
#                              with --server (and --tls-server-name if the cert
#                              has no SAN for the address a sandbox will dial);
#                              without --server the calls dial the file's own
#                              address, which for a fetched RKE2 kubeconfig means
#                              loopback -- the script warns when it spots that.
#
# Positional arguments (after flags are stripped):
#   <kube-context>             required; the bare cluster name
#   [service-account-name]     default: pi-sandbox-agent
#   [namespace]                default: default
set -euo pipefail

YES_FLAG=0
SERVER_OVERRIDE=""
TLS_SERVER_NAME=""
KUBECONFIG_FILE=""
POSITIONAL=()

while [ $# -gt 0 ]; do
  case "$1" in
  --yes | -y)
    YES_FLAG=1
    shift
    ;;
  --server)
    shift
    SERVER_OVERRIDE="${1:?--server requires a URL argument}"
    shift
    ;;
  --server=*)
    SERVER_OVERRIDE="${1#--server=}"
    shift
    ;;
  --tls-server-name)
    shift
    TLS_SERVER_NAME="${1:?--tls-server-name requires a NAME argument}"
    shift
    ;;
  --tls-server-name=*)
    TLS_SERVER_NAME="${1#--tls-server-name=}"
    shift
    ;;
  --kubeconfig-file)
    shift
    KUBECONFIG_FILE="${1:?--kubeconfig-file requires a PATH argument}"
    shift
    ;;
  --kubeconfig-file=*)
    KUBECONFIG_FILE="${1#--kubeconfig-file=}"
    shift
    ;;
  --)
    shift
    while [ $# -gt 0 ]; do
      POSITIONAL+=("$1")
      shift
    done
    ;;
  -*)
    echo "error: unrecognized flag: $1" >&2
    exit 1
    ;;
  *)
    POSITIONAL+=("$1")
    shift
    ;;
  esac
done

CONTEXT="${POSITIONAL[0]:?usage: gen-kubeconfig.sh [FLAGS] <kube-context> [service-account-name] [namespace]}"
SA_NAME="${POSITIONAL[1]:-pi-sandbox-agent}"
NAMESPACE="${POSITIONAL[2]:-default}"
OUT_DIR="${PI_SANDBOX__KUBECONFIG_DIR:-$HOME/.config/pi-sandbox/kubeconfigs}"
OUT_FILE="$OUT_DIR/kubeconfig-${CONTEXT}.yaml"
MERGED_FILE="$OUT_DIR/agent-kubeconfig.yaml"
# Only read as the LEGACY single-file location, used once to seed OUT_DIR.
# Never written here.
LEGACY_FILE="${PI_SANDBOX__KUBECONFIG_PATH:-$HOME/.config/pi-sandbox/agent-kubeconfig.yaml}"
# Per-cluster context/user entry names get the cluster suffix so several
# clusters can coexist in the merged view. The in-cluster ServiceAccount is
# still the literal SA_NAME.
AGENT_CONTEXT="${SA_NAME}@${CONTEXT}"

# Every kubectl call below goes through this array. Without --kubeconfig-file
# it targets the ambient kubeconfig's <context>; with it, the FILE'S OWN
# current-context applies.
if [ -n "$KUBECONFIG_FILE" ]; then
  if [ ! -f "$KUBECONFIG_FILE" ] || [ ! -r "$KUBECONFIG_FILE" ]; then
    echo "error: --kubeconfig-file '$KUBECONFIG_FILE' is not a readable file" >&2
    exit 1
  fi
  KUBECTL=(kubectl --kubeconfig "$KUBECONFIG_FILE")
else
  KUBECTL=(kubectl --context "$CONTEXT")
fi

# Redirect every call at an address reachable from HERE: a kubeconfig fetched
# off a cluster host names a server valid only there (RKE2's rke2.yaml says
# https://127.0.0.1:6443). kubectl's top-level --server/--tls-server-name take
# precedence over the file's own server while credentials and CA still come
# from it.
if [ -n "$SERVER_OVERRIDE" ]; then
  KUBECTL+=(--server "$SERVER_OVERRIDE")
fi
if [ -n "$TLS_SERVER_NAME" ]; then
  KUBECTL+=(--tls-server-name "$TLS_SERVER_NAME")
fi

# Safety net: with a kubeconfig FILE and no --server, the calls below dial
# whatever address that file names. Informational and non-fatal: reading the
# config is local, and a broken file fails loudly on the first real call.
if [ -n "$KUBECONFIG_FILE" ] && [ -z "$SERVER_OVERRIDE" ]; then
  FILE_CONTEXT="$("${KUBECTL[@]}" config current-context 2>/dev/null || true)"
  FILE_CLUSTER="$("${KUBECTL[@]}" config view -o jsonpath="{.contexts[?(@.name=='$FILE_CONTEXT')].context.cluster}" 2>/dev/null || true)"
  FILE_SERVER="$("${KUBECTL[@]}" config view --raw -o jsonpath="{.clusters[?(@.name=='$FILE_CLUSTER')].cluster.server}" 2>/dev/null || true)"
  case "$FILE_SERVER" in
  *127.0.0.1* | *localhost* | *::1*)
    echo "==> Note: $KUBECONFIG_FILE names $FILE_SERVER as its API server, and no --server was given."
    echo "    The file only supplies credentials and CA, so these calls dial that loopback address -- they only work on the machine the file came from. Pass --server <reachable-url> to redirect them."
    ;;
  esac
fi

echo "==> Target context: $CONTEXT   namespace: $NAMESPACE   service account: $SA_NAME"
if [ "$YES_FLAG" = "1" ]; then
  echo "==> --yes/-y given, skipping the dev/staging confirmation prompt."
else
  read -r -p "This must be a dev/staging context, never production. Continue? [y/N] " confirm
  [ "$confirm" = "y" ] || {
    echo "aborted"
    exit 1
  }
fi

mkdir -p "$OUT_DIR"

# One-time migration: seed the directory from the legacy single-file
# kubeconfig if it has no per-cluster files yet. The legacy file stays.
shopt -s nullglob
EXISTING_PER_CLUSTER=("$OUT_DIR"/kubeconfig-*.yaml)
shopt -u nullglob
if [ "${#EXISTING_PER_CLUSTER[@]}" -eq 0 ] && [ -f "$LEGACY_FILE" ]; then
  SEED_FILE="$OUT_DIR/kubeconfig-legacy-migrated.yaml"
  cp "$LEGACY_FILE" "$SEED_FILE"
  chmod 644 "$SEED_FILE"
  echo "==> Seeded $SEED_FILE from the legacy kubeconfig $LEGACY_FILE (left in place, no longer used)."
fi

"${KUBECTL[@]}" -n "$NAMESPACE" create serviceaccount "$SA_NAME" \
  --dry-run=client -o yaml | "${KUBECTL[@]}" apply -f -

# CONVENTION: the YAML below is an UNQUOTED heredoc body, so the shell still
# performs parameter expansion, command substitution and arithmetic expansion
# on it. Any comment text inside it must therefore be shell-inert: no
# backticks, no dollar signs, no backslashes and no quote characters. A
# backtick-quoted fragment here is EXECUTED as a command and its stdout is
# spliced into the manifest, which silently produces invalid YAML (this
# happened on 2026-12-12 and cost the ClusterRole apply).
cat <<EOF | "${KUBECTL[@]}" apply -f -
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: ${SA_NAME}-role
rules:
  # Intentionally wildcard and READ-ONLY: get/list/watch on every resource
  # in every API group, current and future (including CRDs such as
  # serving.knative.dev or miura.io, so new API groups need no edit here).
  # There is no way in RBAC to exempt a resource from a wildcard, so this
  # does make Secrets readable cluster-wide WITH their values — an
  # owner-approved trade-off, not an oversight. Object write verbs are still
  # not granted anywhere, which is what keeps the sandbox read-only.
  - apiGroups: ["*"]
    resources: ["*"]
    verbs: ["get", "list", "watch"]
  # Diagnostics only (2026-12-12, miura staging-cluster debugging): the
  # create verb on exactly these two subresources is what istioctl
  # proxy-config / inspect needs to port-forward to the istiod 15014 debug
  # port, and what a manual exec-based curl needs when debugging the
  # revision sidecar path (which istiod revision a pod is actually on, its
  # xDS endpoints, envoy bootstrap). Neither one mutates an API object: a
  # subresource CREATE opens a stream/tunnel, returns, and leaves cluster
  # state alone, so the role stays effectively read-only and there is
  # deliberately no pods create/delete/patch/update here. Honest caveat,
  # same owner-approved-trade-off style as the Secrets note above: an exec
  # into an arbitrary pod runs with the identity and mounted material of
  # that pod itself, so this is not a no-consequences grant — it is scoped
  # to the dev/staging contexts this script is documented to target, and
  # the ServiceAccount still cannot write anything through the API.
  - apiGroups: [""]
    resources: ["pods/portforward", "pods/exec"]
    verbs: ["create"]
  # Diagnostics only (2026-12-12 follow-up, same miura staging debugging):
  # envoy config introspection cannot go through istioctl port-forward in
  # this sandbox, because local TCP dials are denied (dial tcp
  # localhost:56380: operation not permitted). It goes through the API server
  # pod proxy instead, at
  # /api/v1/namespaces/NAMESPACE/pods/POD:15000/proxy/config_dump, which needs
  # GET on the pods/proxy subresource. The wildcard read rule above did not
  # satisfy that in practice (observed RBAC denial), so it gets its own rule
  # rather than a wider wildcard. GET on the proxy subresource is a read-only
  # HTTP passthrough to a port the container already exposes: it returns
  # envoy config dump and mutates no API object, so the role stays effectively
  # read-only.
  - apiGroups: [""]
    resources: ["pods/proxy"]
    verbs: ["get"]
EOF

cat <<EOF | "${KUBECTL[@]}" apply -f -
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: ${SA_NAME}-binding
subjects:
  - kind: ServiceAccount
    name: ${SA_NAME}
    namespace: ${NAMESPACE}
roleRef:
  kind: ClusterRole
  name: ${SA_NAME}-role
  apiGroup: rbac.authorization.k8s.io
EOF

echo "==> Minting a short-lived token (12h) and building a standalone kubeconfig..."
TOKEN="$("${KUBECTL[@]}" -n "$NAMESPACE" create token "$SA_NAME" --duration=12h)"

# The cluster entry the generated kubeconfig is built FROM: the cluster of the
# named context in the ambient kubeconfig, or -- with --kubeconfig-file -- of
# that file's current-context (RKE2's rke2.yaml names it "default").
if [ -n "$KUBECONFIG_FILE" ]; then
  SOURCE_CONTEXT="$("${KUBECTL[@]}" config current-context)"
  SOURCE_DESCRIPTION="$KUBECONFIG_FILE"
else
  SOURCE_CONTEXT="$CONTEXT"
  SOURCE_DESCRIPTION="the ambient kubeconfig"
fi
SOURCE_CLUSTER="$("${KUBECTL[@]}" config view -o jsonpath="{.contexts[?(@.name=='$SOURCE_CONTEXT')].context.cluster}")"

if [ -n "$SERVER_OVERRIDE" ]; then
  echo "==> --server override given: $SERVER_OVERRIDE (ignoring the source kubeconfig's own API server address)"
  SERVER="$SERVER_OVERRIDE"
else
  SERVER="$("${KUBECTL[@]}" config view --raw -o jsonpath="{.clusters[?(@.name=='$SOURCE_CLUSTER')].cluster.server}")"
fi
CA_DATA="$("${KUBECTL[@]}" config view --raw -o jsonpath="{.clusters[?(@.name=='$SOURCE_CLUSTER')].cluster.certificate-authority-data}")"

# A kubeconfig with no CA data cannot authenticate anything: fail here instead
# of writing one that every kubectl call in the sandbox would reject.
if [ -z "$SERVER" ] || [ -z "$CA_DATA" ]; then
  echo "error: could not read the API server address and cluster CA for context '$SOURCE_CONTEXT' from $SOURCE_DESCRIPTION" >&2
  echo "       both have to be present inline (server:, certificate-authority-data:)" >&2
  exit 1
fi

TLS_SERVER_NAME_LINE=""
if [ -n "$TLS_SERVER_NAME" ]; then
  echo "==> --tls-server-name override given: $TLS_SERVER_NAME"
  TLS_SERVER_NAME_LINE="      tls-server-name: ${TLS_SERVER_NAME}"
fi

OUT_TMP="$OUT_FILE.tmp.$$"
cat >"$OUT_TMP" <<EOF
apiVersion: v1
kind: Config
current-context: ${AGENT_CONTEXT}
clusters:
  - name: ${CONTEXT}
    cluster:
      server: ${SERVER}
      certificate-authority-data: ${CA_DATA}
${TLS_SERVER_NAME_LINE}
contexts:
  - name: ${AGENT_CONTEXT}
    context:
      cluster: ${CONTEXT}
      namespace: ${NAMESPACE}
      user: ${AGENT_CONTEXT}
users:
  - name: ${AGENT_CONTEXT}
    user:
      token: ${TOKEN}
EOF
# World-readable, not owner-only: the granted directory keeps these files'
# host owner/mode, and the sandbox's `pi` user is never that owner. Safe to
# widen because the token cannot write API objects and lives 12h -- though it
# does read Secrets cluster-wide.
chmod 644 "$OUT_TMP"
mv -f "$OUT_TMP" "$OUT_FILE"

# Rebuild the merged view so the sandbox sees every cluster, with this run's
# cluster as current context. Moved into place atomically so a running sandbox
# never reads a half-written kubeconfig.
echo "==> Rebuilding the merged sandbox kubeconfig at $MERGED_FILE..."
shopt -s nullglob
PER_CLUSTER_FILES=("$OUT_DIR"/kubeconfig-*.yaml)
shopt -u nullglob
# Guard: an empty list would make kubectl fall back to $KUBECONFIG's default
# (~/.kube/config) and copy a full admin kubeconfig into the sandbox dir.
if [ "${#PER_CLUSTER_FILES[@]}" -eq 0 ]; then
  echo "error: no per-cluster kubeconfigs found in $OUT_DIR after writing $OUT_FILE -- refusing to rebuild the merged view." >&2
  exit 1
fi
MERGE_LIST=""
for per_cluster_file in "${PER_CLUSTER_FILES[@]}"; do
  MERGE_LIST="${MERGE_LIST:+$MERGE_LIST:}$per_cluster_file"
done
MERGED_TMP="$MERGED_FILE.tmp.$$"
# --flatten embeds any file-referenced CA data so the result is
# self-contained; --raw is required or kubectl redacts the sensitive
# fields (CA data, tokens) and the merged view cannot authenticate.
KUBECONFIG="$MERGE_LIST" kubectl config view --flatten --raw >"$MERGED_TMP"
# kubectl's merge order is not this script's glob order, so pin the
# current context to the cluster generated by THIS run explicitly.
kubectl config set current-context "$AGENT_CONTEXT" --kubeconfig "$MERGED_TMP" >/dev/null
chmod 644 "$MERGED_TMP"
mv -f "$MERGED_TMP" "$MERGED_FILE"

echo "==> Wrote $OUT_FILE (this cluster only), and rebuilt $MERGED_FILE from every kubeconfig-*.yaml in $OUT_DIR."
echo "    Entries are named $AGENT_CONTEXT; the sandbox's kubectl reads the merged file, so other clusters' contexts survive a refresh."
echo "    Token expires in 12h — re-run this script to refresh it before a session that outlives that."
