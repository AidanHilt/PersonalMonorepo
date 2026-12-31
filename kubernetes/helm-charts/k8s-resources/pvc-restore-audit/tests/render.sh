#!/usr/bin/env bash
#
# Asserts the rendered contract of the pvc-restore-audit chart, the two enablement layers above it,
# and the Application staging's master-stack renders from them. Run it as `bash tests/render.sh`
# from anywhere in the repository.
#
# Helm is the only tool it needs. It cannot see inside the image: what `serve` and `verify` actually
# do is the image's own tests (nix/custom-images), not here. See ../README.md, "Render check".

set -euo pipefail

chart_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
repo_root=$(cd "${chart_dir}/../../../.." && pwd)
helm_bin=${HELM:-helm}

work_dir=$(mktemp -d)
failures=0

cleanup() {
  rm -rf "${work_dir}"
}
trap cleanup EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  failures=$((failures + 1))
}

require_tool() {
  if ! command -v "$1" >/dev/null 2>&1; then
    printf 'missing required tool: %s\n' "$1" >&2
    exit 1
  fi
}

# Rendered manifests keep the templates' own comment lines, and those comments discuss the very
# fields the assertions below reject (a `dataSource`, an opt-out label). Comments are stripped
# first so every assertion is about an object and never about prose.
strip_comments() {
  grep -v -E '^[[:space:]]*#' <"$1" || true
}

# One folded block scalar is one expression once YAML parses it, so the remaining text is
# compared with its whitespace runs collapsed.
normalize() {
  tr -s '[:space:]' ' ' <"$1"
}

# want asserts that the rendered, normalized chart carries a fragment.
want() {
  local description="$1" document="$2" fragment="$3"
  if ! grep -Fq -- "${fragment}" <<<"$(normalize "${document}")"; then
    fail "${description} is missing from the rendered chart"
  fi
}

# reject asserts the opposite: a fragment the contract must not carry.
reject() {
  local description="$1" document="$2" fragment="$3"
  if grep -Fq -- "${fragment}" <<<"$(normalize "${document}")"; then
    fail "${description} is present in the rendered chart"
  fi
}

# integer_env asserts that an env var's rendered value is a base-10 integer string. Helm decodes
# every number in a values file through encoding/json, so a bound arrives at the template as a
# float64, and a bare `quote` renders 67108864 as `6.7108864e+07` -- which the audit's
# strconv.ParseInt rejects, leaving the pod unable to get past its configuration.
integer_env() {
  local description="$1" document="$2" name="$3" found
  found=$(grep -A 1 -E "^[[:space:]]*- name: ${name}$" "${document}" || true)
  if ! grep -Eq '^[[:space:]]*value: "[0-9]+"$' <<<"${found}"; then
    fail "${description} is not a base-10 integer string"
  fi
}

# block prints one top-level entry of a values file: the key's own line and every line indented
# under it, ending at the next top-level key.
block() {
  local file="$1" key="$2"
  awk -v key="${key}:" '
    $0 == key { inblock = 1; print; next }
    inblock && /^[^[:space:]]/ { inblock = 0 }
    inblock { print }
  ' "${file}"
}

# application prints the one Application metadata.name $2 out of the rendered stream in $1, and
# nothing when the stream carries none.
application() {
  awk -v name="$2" '
    /^---[[:space:]]*$/ {
      if (target) {
        printf "%s", doc
        target = 0
        exit
      }
      doc = ""
      next
    }
    { doc = doc $0 "\n" }
    $0 == "  name: " name { target = 1 }
    END { if (target) printf "%s", doc }
  ' "$1"
}

# revision prints the revision the Application in $1 pulls its chart from.
revision() {
  awk '$1 == "targetRevision:" { print $2; exit }' "$1"
}

require_tool "${helm_bin}"

disabled=${work_dir}/disabled.yaml
enabled=${work_dir}/enabled.yaml
enabled_objects=${work_dir}/enabled-objects.yaml

"${helm_bin}" template pvc-restore-audit "${chart_dir}" --namespace restore-audit >"${disabled}"
"${helm_bin}" template pvc-restore-audit "${chart_dir}" --namespace restore-audit \
  --set enabled=true >"${enabled}"
strip_comments "${enabled}" >"${enabled_objects}"

# Off stays off: a chart that rendered its claim and pod by default would deploy a ledger writer
# into any cluster that happened to sync the chart.
if grep -q 'kind:' "${disabled}"; then
  fail "the disabled chart renders objects"
fi

# One pod, replaced rather than rolled, so the ReadWriteOnce claim and the single host directory
# never have two writers.
if [[ "$(grep -c '^kind: Deployment' "${enabled}")" -ne 1 ]]; then
  fail "the enabled chart does not render exactly one Deployment"
fi
want "the single replica" "${enabled_objects}" 'replicas: 1'
want "the recreate strategy" "${enabled_objects}" 'type: Recreate'
reject "a rolling update" "${enabled_objects}" 'RollingUpdate'

# The shared uid/gid contract: the process, the pod, and the fsGroup the claim is handed over to.
want "the pod uid" "${enabled_objects}" 'runAsUser: 20001'
want "the pod gid" "${enabled_objects}" 'runAsGroup: 20001'
want "the claim fsGroup" "${enabled_objects}" 'fsGroup: 20001'
want "the non-root guard" "${enabled_objects}" 'runAsNonRoot: true'
want "the privilege-escalation guard" "${enabled_objects}" 'allowPrivilegeEscalation: false'
want "the read-only root filesystem" "${enabled_objects}" 'readOnlyRootFilesystem: true'
want "the seccomp profile" "${enabled_objects}" 'type: RuntimeDefault'
reject "a privileged container" "${enabled_objects}" 'privileged: true'

# The image contract, pinned to one released tag, and the subcommand this Deployment runs.
want "the image" "${enabled_objects}" 'image: "ghcr.io/aidanhilt/pvc-restore-audit:0.1.0"'
want "the binary" "${enabled_objects}" '- /bin/pvc-restore-audit'
want "the serve subcommand" "${enabled_objects}" '- serve'

# Every variable the shared contract names, and the two defaults the fail-closed bound reads.
for env_name in POD_NAMESPACE PVC_NAME LONGHORN_NAMESPACE RECURRING_JOB DATA_DIR AUDIT_DIR \
  MAX_DATA_BYTES MAX_AUDIT_BYTES; do
  want "the ${env_name} variable" "${enabled_objects}" "name: ${env_name}"
done
want "the namespace from the downward API" "${enabled_objects}" 'fieldPath: metadata.namespace'
want "the audited claim name" "${enabled_objects}" 'value: "pvc-restore-audit-data"'
want "the Longhorn namespace" "${enabled_objects}" 'value: "longhorn-system"'
want "the recurring job" "${enabled_objects}" 'value: "longhorn-backup-frequent"'
want "the data directory" "${enabled_objects}" 'value: "/data"'
want "the audit directory" "${enabled_objects}" 'value: "/audit"'
want "the data bound" "${enabled_objects}" 'value: "67108864"'
want "the audit bound" "${enabled_objects}" 'value: "100663296"'
# Those two are the staging-style round trip: Helm's own values decode handed the template a
# float64 for each, which is what rendered `6.7108864e+07` into the cluster.
integer_env "the default data bound" "${enabled_objects}" MAX_DATA_BYTES
integer_env "the default audit bound" "${enabled_objects}" MAX_AUDIT_BYTES

# Both mounts, and the ledger host path as a directory that must already exist.
want "the data mount" "${enabled_objects}" 'mountPath: /data'
want "the audit mount" "${enabled_objects}" 'mountPath: /audit'
want "the ledger host path" "${enabled_objects}" 'path: /var/lib/staging-restore-audit'
want "the existing-directory type" "${enabled_objects}" 'type: Directory'
reject "a self-creating host path" "${enabled_objects}" 'DirectoryOrCreate'

# The claim's half of the restore path: the group label, the `source` marker that is what makes
# Longhorn carry it onto the volume, and no decision taken away from admission.
want "the recurring-job group label" "${enabled_objects}" 'recurring-job-group.longhorn.io/frequent: enabled'
want "the recurring-job source marker" "${enabled_objects}" 'recurring-job.longhorn.io/source: enabled'
want "the single access mode" "${enabled_objects}" '- ReadWriteOnce'
reject "a claim data source" "${enabled_objects}" 'dataSource'
reject "the auto-restore opt-out" "${enabled_objects}" 'miura.io/auto-restore'
reject "a per-job recurring label" "${enabled_objects}" 'recurring-job.longhorn.io/longhorn-backup-'

# Read-only everywhere: the audit reports, it never repairs.
reject "a patch verb" "${enabled_objects}" '- patch'
reject "a create verb" "${enabled_objects}" '- create'
reject "an update verb" "${enabled_objects}" '- update'
reject "a delete verb" "${enabled_objects}" '- delete'

# The namespace's opt-out from the mesh, which is the design half of the pair the exclude list in
# kyverno-policies completes, plus the scope split (namespaced versus cluster-scoped resources)
# and the second namespace the Longhorn CRs are read in.
want "the injection-policy annotation" "${enabled_objects}" 'istio.io/injection-policy: "disabled"'
want "the longhorn-system role" "${enabled_objects}" 'namespace: longhorn-system'
want "the cluster-scoped role" "${enabled_objects}" 'kind: ClusterRole'
want "the claim namespace" "${enabled_objects}" 'namespace: restore-audit'

# Custom limits, in the two shapes a value arrives in: an exponent-notated float and a plain
# integer. Both still have to reach the pod in base-10 integer form.
custom=${work_dir}/custom-limits.yaml
custom_objects=${work_dir}/custom-limits-objects.yaml
custom_values=${work_dir}/custom-limits-values.yaml
cat >"${custom_values}" <<'EOF'
enabled: true
maxDataBytes: 1.34217728e+08
maxAuditBytes: 33554432
EOF
"${helm_bin}" template pvc-restore-audit "${chart_dir}" --namespace restore-audit \
  -f "${custom_values}" >"${custom}"
strip_comments "${custom}" >"${custom_objects}"
want "the custom data bound" "${custom_objects}" 'value: "134217728"'
want "the custom audit bound" "${custom_objects}" 'value: "33554432"'
integer_env "the custom data bound" "${custom_objects}" MAX_DATA_BYTES
integer_env "the custom audit bound" "${custom_objects}" MAX_AUDIT_BYTES

# Enablement: the master-stack entry is the default, and staging is the only override. Both are
# values files rather than rendered manifests, so they are read directly.
master_values="${repo_root}/kubernetes/helm-charts/k8s-resources/master-stack/values.yaml"
staging_values="${repo_root}/kubernetes/argocd/configuration-data/staging-cluster/master-stack.yaml"

master_entry=""
if ! master_entry=$(block "${master_values}" "pvc-restore-audit"); then
  fail "the master-stack values file could not be read for the pvc-restore-audit entry"
elif [[ -z ${master_entry} ]]; then
  fail "the master-stack values carry no pvc-restore-audit entry"
else
  if ! grep -Fq 'enabled: false' <<<"${master_entry}"; then
    fail "the master-stack entry is enabled by default"
  fi
  if ! grep -Fq 'gitPath: kubernetes/helm-charts/k8s-resources/pvc-restore-audit' <<<"${master_entry}"; then
    fail "the master-stack entry does not point at this chart"
  fi
  if ! grep -Fq 'destinationNamespace: restore-audit' <<<"${master_entry}"; then
    fail "the master-stack entry does not target the chart's own namespace"
  fi
fi

staging_entry=""
if ! staging_entry=$(block "${staging_values}" "pvc-restore-audit"); then
  fail "the staging master-stack values file could not be read for the pvc-restore-audit entry"
elif [[ -z ${staging_entry} ]]; then
  fail "staging does not enable the pvc-restore-audit entry"
elif ! grep -Fq 'enabled: true' <<<"${staging_entry}"; then
  fail "staging does not enable the pvc-restore-audit entry"
fi

# --- what ArgoCD actually applies -------------------------------------------
#
# The two layers above are values files. What the cluster sees is the Application master-stack
# renders from them, after `tpl` has run over the entry's `defaultValues`, so the revision, the
# chart-level enablement and the image overrides are only proven by rendering it.
master_stack_chart="${repo_root}/kubernetes/helm-charts/k8s-resources/master-stack"
staging_render="${work_dir}/staging-master-stack.yaml"
staging_app="${work_dir}/staging-pvc-restore-audit.yaml"
staging_app_objects="${work_dir}/staging-pvc-restore-audit-objects.yaml"
staging_peer="${work_dir}/staging-rclone-bridge.yaml"
staging_chart_values="${work_dir}/staging-chart-values.yaml"
staging_chart="${work_dir}/staging-chart.yaml"
staging_chart_objects="${work_dir}/staging-chart-objects.yaml"

# master-stack renders k8s-resources-common's enablement helpers, so its declared dependency has to
# be in the chart's (gitignored) charts/ directory first. `build` resolves the existing Chart.lock
# and never rewrites it.
if ! compgen -G "${master_stack_chart}/charts/k8s-resources-common*" >/dev/null; then
  if ! "${helm_bin}" dependency build "${master_stack_chart}" >/dev/null; then
    printf 'the master-stack chart dependencies could not be built\n' >&2
    exit 1
  fi
fi
"${helm_bin}" template master-stack "${master_stack_chart}" -f "${staging_values}" >"${staging_render}"

application "${staging_render}" pvc-restore-audit >"${staging_app}"
if [[ ! -s ${staging_app} ]]; then
  fail "the rendered staging master-stack carries no pvc-restore-audit Application"
else
  strip_comments "${staging_app}" >"${staging_app_objects}"
  if [[ "$(revision "${staging_app}")" != project-rockhard/backup-audit ]]; then
    fail "the rendered staging Application does not pull its chart from project-rockhard/backup-audit"
  fi
  want "the chart path" "${staging_app_objects}" 'path: kubernetes/helm-charts/k8s-resources/pvc-restore-audit'
  want "the destination namespace" "${staging_app_objects}" 'namespace: restore-audit'
  # The chart values ArgoCD passes to helm: the chart's own switch, and the branch image it re-pulls
  # on every start.
  want "the chart-level enablement" "${staging_app_objects}" 'enabled: true'
  want "the branch image tag" "${staging_app_objects}" 'tag: project-rockhard-backup-audit'
  want "the branch image pull policy" "${staging_app_objects}" 'pullPolicy: Always'
fi

# The revision override is that Application's alone: every other one still tracks the cluster's
# global gitRevision, whatever that value happens to be.
global_revision=$(awk '$1 == "gitRevision:" { print $2; exit }' "${staging_values}")
application "${staging_render}" rclone-bridge >"${staging_peer}"
if [[ ! -s ${staging_peer} ]]; then
  fail "the rendered staging master-stack carries no rclone-bridge Application"
elif [[ -z ${global_revision} ]]; then
  fail "the staging master-stack values name no global gitRevision to compare a peer against"
elif [[ "$(revision "${staging_peer}")" != "${global_revision}" ]]; then
  fail "an Application other than pvc-restore-audit left the global gitRevision"
fi

# The same values, handed to the chart directly: what the pod is, which image it runs, and how that
# image is fetched. `defaultValues` is a block scalar, so its body is already a values file.
awk '
  /^  defaultValues:[[:space:]]*[|]/ { in_values = 1; next }
  in_values && (/^    / || /^[[:space:]]*$/) { sub(/^    /, ""); print; next }
  in_values { exit }
' <<<"${staging_entry}" >"${staging_chart_values}"
if [[ ! -s ${staging_chart_values} ]]; then
  fail "the staging entry carries no chart values to render the chart with"
else
  "${helm_bin}" template pvc-restore-audit "${chart_dir}" --namespace restore-audit \
    -f "${staging_chart_values}" >"${staging_chart}"
  strip_comments "${staging_chart}" >"${staging_chart_objects}"
  if [[ "$(grep -c '^kind: Deployment' "${staging_chart}")" -ne 1 ]]; then
    fail "the staging values do not render exactly one Deployment"
  fi
  want "the staging claim" "${staging_chart_objects}" 'kind: PersistentVolumeClaim'
  want "the branch image" "${staging_chart_objects}" 'image: "ghcr.io/aidanhilt/pvc-restore-audit:project-rockhard-backup-audit"'
  want "the branch pull policy" "${staging_chart_objects}" 'imagePullPolicy: Always'
  reject "a staging restart that rolls the pod" "${staging_chart_objects}" 'RollingUpdate'
  # The rendered staging pod carries the same float64-decoded bounds the default render does.
  integer_env "the staging data bound" "${staging_chart_objects}" MAX_DATA_BYTES
  integer_env "the staging audit bound" "${staging_chart_objects}" MAX_AUDIT_BYTES
fi

if [[ ${failures} -gt 0 ]]; then
  printf '%d assertion(s) failed\n' "${failures}" >&2
  exit 1
fi

printf 'the rendered pvc-restore-audit chart carries its contract\n'
