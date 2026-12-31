#!/usr/bin/env bash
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
LEGACY_FILE="${PI_SANDBOX__KUBECONFIG_PATH:-$HOME/.config/pi-sandbox/agent-kubeconfig.yaml}"
AGENT_CONTEXT="${SA_NAME}@${CONTEXT}"

if [ -n "$KUBECONFIG_FILE" ]; then
  if [ ! -f "$KUBECONFIG_FILE" ] || [ ! -r "$KUBECONFIG_FILE" ]; then
    echo "error: --kubeconfig-file '$KUBECONFIG_FILE' is not a readable file" >&2
    exit 1
  fi
  KUBECTL=(kubectl --kubeconfig "$KUBECONFIG_FILE")
else
  KUBECTL=(kubectl --context "$CONTEXT")
fi

if [ -n "$SERVER_OVERRIDE" ]; then
  KUBECTL+=(--server "$SERVER_OVERRIDE")
fi
if [ -n "$TLS_SERVER_NAME" ]; then
  KUBECTL+=(--tls-server-name "$TLS_SERVER_NAME")
fi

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

cat <<EOF | "${KUBECTL[@]}" apply -f -
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: ${SA_NAME}-role
rules:
  - apiGroups: ["*"]
    resources: ["*"]
    verbs: ["get", "list", "watch"]
  - apiGroups: [""]
    resources: ["pods/portforward", "pods/exec"]
    verbs: ["create"]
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
chmod 644 "$OUT_TMP"
mv -f "$OUT_TMP" "$OUT_FILE"

echo "==> Rebuilding the merged sandbox kubeconfig at $MERGED_FILE..."
shopt -s nullglob
PER_CLUSTER_FILES=("$OUT_DIR"/kubeconfig-*.yaml)
shopt -u nullglob
if [ "${#PER_CLUSTER_FILES[@]}" -eq 0 ]; then
  echo "error: no per-cluster kubeconfigs found in $OUT_DIR after writing $OUT_FILE -- refusing to rebuild the merged view." >&2
  exit 1
fi
MERGE_LIST=""
for per_cluster_file in "${PER_CLUSTER_FILES[@]}"; do
  MERGE_LIST="${MERGE_LIST:+$MERGE_LIST:}$per_cluster_file"
done
MERGED_TMP="$MERGED_FILE.tmp.$$"
KUBECONFIG="$MERGE_LIST" kubectl config view --flatten --raw >"$MERGED_TMP"
kubectl config set current-context "$AGENT_CONTEXT" --kubeconfig "$MERGED_TMP" >/dev/null
chmod 644 "$MERGED_TMP"
mv -f "$MERGED_TMP" "$MERGED_FILE"

echo "==> Wrote $OUT_FILE (this cluster only), and rebuilt $MERGED_FILE from every kubeconfig-*.yaml in $OUT_DIR."
echo "    Entries are named $AGENT_CONTEXT; the sandbox's kubectl reads the merged file, so other clusters' contexts survive a refresh."
echo "    Token expires in 12h — re-run this script to refresh it before a session that outlives that."
