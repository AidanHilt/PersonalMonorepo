#!/usr/bin/env bash
# nix run .#gen-kubeconfig -- [FLAGS] <dev-or-staging-context> [service-account-name] [namespace]
#
# Kubeconfig context names are the BARE cluster name (`qa-cluster`,
# `staging-cluster`): `cluster-setup` renames kind's own `kind-<name>`
# cluster/user/context entries to `<name>` right after creating a cluster, and
# `staging-cluster-setup` passes the RKE2 cluster's own name for the kubeconfig
# it generates. This script itself just takes whatever context it is given —
# it does no prefix handling of its own.
#
# Generates a dedicated, RBAC-scoped kubeconfig for the `pi` container.
# NEVER points this at a production context — it operates
# against whatever context you pass in, so double check `kubectl config
# get-contexts` first and pass a dev/staging one explicitly.
#
# This creates:
#   - a ServiceAccount in the target namespace
#   - a ClusterRole that is wildcard READ-ONLY: get/list/watch on every
#     resource in every API group, current and future (CRDs included), so
#     no per-CRD edit is ever needed here. That necessarily covers Secrets
#     cluster-wide WITH VALUES readable — owner-approved, since RBAC has no
#     deny rules and no metadata-only mode. The ONLY non-read verbs it adds
#     are `create` on the two diagnostic subresources pods/portforward and
#     pods/exec (see the rule's own comment for why)
#   - a ClusterRoleBinding
#   - a short-lived (12h, refreshed by re-running this script) token
#     bound into a per-cluster kubeconfig at
#     $PI_SANDBOX__KUBECONFIG_DIR/kubeconfig-<context>.yaml, plus a
#     rebuilt merged view at <that directory>/agent-kubeconfig.yaml --
#     the file the sandbox's kubectl reads (see "Sandbox kubeconfig
#     layout" below).
#
# Sandbox kubeconfig layout (multi-cluster):
#   $PI_SANDBOX__KUBECONFIG_DIR (default ~/.config/pi-sandbox/kubeconfigs)
#   holds one kubeconfig FILE per cluster:
#     - kubeconfig-<context>.yaml is THIS cluster's scoped kubeconfig. It
#       is the only file this script overwrites, so setting up a second
#       cluster adds to the sandbox's view instead of replacing it.
#     - agent-kubeconfig.yaml is the merged view: `kubectl config view
#       --flatten` over every kubeconfig-*.yaml in that directory,
#       rebuilt at the end of every run, with current-context set to the
#       cluster THIS run just generated. The sandbox's `kubectl` points
#       its KUBECONFIG at that file and start-pi-agent grants the whole
#       directory, so a post-launch re-run of this script propagates into
#       an already-running session without a relaunch.
#   Per-cluster context AND user entry names are uniquified as
#   `pi-sandbox-agent@<context>` (the cluster entry keeps the bare
#   `<context>` name) because a merged view cannot hold two entries with
#   the same name; the in-cluster ServiceAccount stays `pi-sandbox-agent`.
#   One-time seeding: if the directory holds no kubeconfig-*.yaml yet and
#   a legacy single-file kubeconfig exists at
#   $PI_SANDBOX__KUBECONFIG_PATH (default
#   ~/.config/pi-sandbox/agent-kubeconfig.yaml), it is copied in as
#   kubeconfig-legacy-migrated.yaml. The legacy file itself is left
#   untouched.
#
# The RBAC layer is the real backstop for anything mutating: the role
# grants no OBJECT write verbs, so create/update/patch/delete on real
# resources stay denied cluster-wide. The only `create` verbs it carries
# are pods/portforward and pods/exec, which open a stream or a tunnel and
# return without touching an API object (istioctl proxy-config/inspect and
# manual exec-based curl debugging need them — see the rule comment). The
# permission-extension `deny` rules on kubectl apply/delete
# (config/agent/extensions/pi-permission-system/config.json) are defense in
# depth on top of that, not a substitute for it.
#
# Flags (may appear anywhere among the arguments, before/after/between the
# positional ones):
#   --yes, -y                 Skip the "must be dev/staging" y/N prompt.
#   --server <url>            Override the generated kubeconfig's cluster
#                              `server:` field instead of the target
#                              context's own API server address (e.g. when
#                              `pi` reaches the cluster through a network
#                              intermediary such as a forwarder sidecar
#                              rather than directly). Every kubectl call
#                              this script makes gets it too, so the run
#                              works with a kubeconfig file whose own
#                              server: is unreachable from here (RKE2's
#                              rke2.yaml names 127.0.0.1).
#   --tls-server-name <name>  Emit `tls-server-name: <name>` under the
#                              generated kubeconfig's cluster entry (e.g.
#                              a SAN on the target API server's cert, when
#                              --server doesn't match a name the cert was
#                              issued for). Every kubectl call this script
#                              makes gets it too, matching --server.
#   --kubeconfig-file <path>   Run every kubectl call against this kubeconfig
#                              file, and read the source cluster's API address
#                              and CA from it, instead of the ambient
#                              kubeconfig's <kube-context>. The file's OWN
#                              current-context is what gets used -- so this is
#                              how a kubeconfig fetched from another machine
#                              (RKE2's /etc/rancher/rke2/rke2.yaml, whose
#                              server: is 127.0.0.1) is consumed. Pair it with
#                              --server (and --tls-server-name if the cert has
#                              no SAN for the address a sandbox will dial):
#                              the file only supplies credentials and the CA,
#                              and --server redirects this script's own calls
#                              as well as the generated cluster entry, so they
#                              reach the cluster from a machine that cannot
#                              dial the file's address. Without --server the
#                              calls dial that address, which for a fetched
#                              RKE2 kubeconfig means loopback -- the script
#                              warns when it spots that.
#
# Positional arguments (in order, after flags are stripped):
#   <kube-context>             required; the bare cluster name
#                              (e.g. `qa-cluster`, not `kind-qa-cluster`)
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
# Only read as the LEGACY single-file location, used once to seed OUT_DIR
# (see the layout notes in the header comment). Never written here.
LEGACY_FILE="${PI_SANDBOX__KUBECONFIG_PATH:-$HOME/.config/pi-sandbox/agent-kubeconfig.yaml}"
# Per-cluster context/user entry names get the cluster suffix so several
# clusters can coexist in the merged view. The ServiceAccount created
# in-cluster is still the literal SA_NAME.
AGENT_CONTEXT="${SA_NAME}@${CONTEXT}"

# Every kubectl call below goes through this array. Without --kubeconfig-file
# it targets the ambient kubeconfig's <context>, exactly as before. With it,
# kubectl reads that file directly and the FILE'S OWN current-context applies,
# which is how a kubeconfig fetched off another machine (RKE2's rke2.yaml) is
# used without ever importing it into this machine's kubeconfig.
if [ -n "$KUBECONFIG_FILE" ]; then
  if [ ! -f "$KUBECONFIG_FILE" ] || [ ! -r "$KUBECONFIG_FILE" ]; then
    echo "error: --kubeconfig-file '$KUBECONFIG_FILE' is not a readable file" >&2
    exit 1
  fi
  KUBECTL=(kubectl --kubeconfig "$KUBECONFIG_FILE")
else
  KUBECTL=(kubectl --context "$CONTEXT")
fi

# Redirect every call at an address that is actually reachable from HERE. The
# source kubeconfig file names its own server, and for a kubeconfig fetched off
# a cluster host that name is only valid there -- RKE2's rke2.yaml says
# https://127.0.0.1:6443. kubectl's top-level --server/--tls-server-name take
# precedence over the kubeconfig's own server while credentials and CA still
# come from the file, so the SA/role/binding/token calls below work from any
# machine that can dial the overridden address. Appended to the shared array so
# every call inherits them; the config-only reads ignore --server harmlessly.
if [ -n "$SERVER_OVERRIDE" ]; then
  KUBECTL+=(--server "$SERVER_OVERRIDE")
fi
if [ -n "$TLS_SERVER_NAME" ]; then
  KUBECTL+=(--tls-server-name "$TLS_SERVER_NAME")
fi

# Safety net: with a kubeconfig FILE and no --server, the calls below dial
# whatever address that file names. For an RKE2 kubeconfig fetched off the
# cluster host that is loopback, so they only work on that host. Informational
# and non-fatal -- reading the config is local, and a broken file fails loudly
# on the first real call anyway.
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
# kubeconfig if the directory has no per-cluster files yet. The legacy
# file stays on disk untouched.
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
# named context in the ambient kubeconfig, or -- with --kubeconfig-file -- the
# cluster of that file's current-context (RKE2's rke2.yaml names it "default").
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
# host owner/mode, and the sandbox's `pi` user (UID 10001) is never that
# owner. Safe to widen because the token inside cannot write API objects
# (its only `create` verbs are the pods/portforward + pods/exec diagnostic
# tunnels) and is short-lived (12h) — though note it does read Secrets
# cluster-wide.
chmod 644 "$OUT_TMP"
mv -f "$OUT_TMP" "$OUT_FILE"

# Rebuild the merged view so the sandbox sees every cluster, with this
# run's cluster as the current context. Written to a temp file and moved
# into place atomically so a running sandbox never reads a half-written
# kubeconfig.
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
