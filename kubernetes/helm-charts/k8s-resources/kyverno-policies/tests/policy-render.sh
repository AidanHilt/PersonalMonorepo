#!/usr/bin/env bash
#
# Asserts the rendered contract of the two gated policies: `pvc-auto-restore` (off by
# default) and `pvc-backup-enrollment` (on by default), plus the read-only ClusterRole
# the enrollment policy's class resolution needs. Run it as
# `bash tests/policy-render.sh` from anywhere in the repository.
#
# Helm is the only tool it needs, and it never executes an expression: no claim is
# mutated, refused or left alone here, and no StorageClass is read. Only a Kyverno API
# server checks a MutatingPolicy's expression, and only a cluster has the class this
# policy resolves. So a pass here is text coverage and nothing more: it cannot prove the
# default-class resolution behaves as written, and this policy is fail-closed and on by
# default, so it has to be validated live before it is enabled anywhere. See "PVC
# auto-restore contract" and "PVC backup enrollment contract" in ../README.md for what is
# and is not established.

set -euo pipefail

chart_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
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

# One folded block scalar is one expression once YAML parses it, so the rendered
# text is compared with its whitespace runs collapsed.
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

# count_fragment prints how many times a fragment occurs in the rendered, normalized
# chart, so an assertion can distinguish one occurrence from two.
count_fragment() {
  local document="$1" fragment="$2" count
  count=$(normalize "${document}" | grep -oF -- "${fragment}" | wc -l) || count=0
  printf '%s' "${count//[[:space:]]/}"
}

require_tool "${helm_bin}"

enabled=${work_dir}/enabled.yaml
disabled=${work_dir}/disabled.yaml
enrollment_off=${work_dir}/enrollment-off.yaml

"${helm_bin}" template kyverno-policies "${chart_dir}" \
  --set pvc-auto-restore.enabled=true >"${enabled}"
"${helm_bin}" template kyverno-policies "${chart_dir}" >"${disabled}"
"${helm_bin}" template kyverno-policies "${chart_dir}" \
  --set pvc-backup-enrollment.enabled=false >"${enrollment_off}"

# Off stays off: the policy is a staging activation, and a chart that rendered it
# by default would refuse claim creates in every cluster that has no index.
if grep -Fq 'pvc-auto-restore' "${disabled}"; then
  fail "the disabled chart renders the policy"
fi

want "the policy resource" "${enabled}" 'kind: MutatingPolicy'
want "the policy name" "${enabled}" 'name: pvc-auto-restore'
want "the fail-closed policy" "${enabled}" 'failurePolicy: Fail'
want "the claim create rule" "${enabled}" 'operations: ["CREATE"]'
want "the claim resource rule" "${enabled}" 'resources: ["persistentvolumeclaims"]'
want "the existing-source variable" "${enabled}" 'has(object.spec.dataSourceRef) && object.spec.dataSourceRef != null'
want "the exact opt-out" "${enabled}" "object.metadata.labels['miura.io/auto-restore'] == 'false'"
want "the absent-versus-empty class distinction" "${enabled}" 'has(object.spec.storageClassName) && object.spec.storageClassName != null'
want "the restored source" "${enabled}" "value: {'apiGroup': 'snapshot.storage.k8s.io', 'kind': 'VolumeSnapshot', 'name': snapshot}"

# The call is Post(url, JSON payload, headers), and its answer is the decoded
# object: a `.body` member does not exist, and a call without the payload would
# ask the Function nothing about the claim. The payload is one homogeneous string
# map, so the claim's own class statement travels as the string "true"/"false".
want "the decision call" "${enabled}" 'http.Post( '
want "the JSON payload and the headers" "${enabled}" \
  ", { 'namespace': string(object.metadata.namespace), 'claim': string(object.metadata.name), 'storageClassName': variables.classSet ? string(object.spec.storageClassName) : '', 'storageClassSpecified': variables.classSet ? 'true' : 'false' }, {'Content-Type': 'application/json'})"

if grep -Fq '.body' "${enabled}"; then
  fail "the decision call reads a response member that http.Post does not return"
fi

# `namespace` is a reserved CEL binding, so the answer's namespace is read into a
# local of another name.
want "the non-reserved response-namespace binding" "${enabled}" 'cel.bind(targetNamespace,'
if grep -Fq 'cel.bind(namespace,' "${enabled}"; then
  fail "the expression binds a local to the reserved CEL name namespace"
fi

# The two bypasses answer before the call: no request, no answer to read, no patch.
want "the bypass short-circuit" "${enabled}" \
  'variables.optedOut || variables.sourced ? [] : cel.bind(answer,'

# An HTTP answer is the decoded JSON object plus the statusCode member Kyverno's
# http library adds, and only a 200 is usable: a non-200 response satisfies neither
# accepted branch, and fresh and restore are counted with statusCode included.
want "the injected-status guard" "${enabled}" \
  'has(answer.statusCode) && type(answer.statusCode) == int ? int(answer.statusCode) : -1'
want "the fresh answer shape" "${enabled}" \
  "statusCode == 200 && action == 'fresh' && answer.size() == 2 ? []"
want "the restore answer shape" "${enabled}" \
  "statusCode == 200 && action == 'restore' && answer.size() == 4 && targetNamespace == string(object.metadata.namespace)"
want "the verified restore condition" "${enabled}" "snapshot.matches('^[a-z0-9]([-a-z0-9.]*[a-z0-9])?\$')"
reject "a one-member fresh shape" "${enabled}" 'answer.size() == 1'
reject "a three-member restore shape" "${enabled}" 'answer.size() == 3'

# Every answer that is not fresh or a verified restore has to abort evaluation:
# a MutatingPolicy has no deny verb, so an unpatched create is the failure mode.
want "the refusal branch" "${enabled}" "value: {'name': int(string(object.metadata.name) + ' is not a restore decision')}"
want "the no-history branch" "${enabled}" '? []'

# --- pvc-backup-enrollment -------------------------------------------------

# On stays on. This policy is the enrollment half of the backup path, so a chart that
# stopped rendering it by default would quietly un-enroll every new claim.
if ! grep -Fq 'pvc-backup-enrollment' "${disabled}"; then
  fail "the default chart renders no backup-enrollment policy"
fi

if grep -Fq 'pvc-backup-enrollment' "${enrollment_off}"; then
  fail "the chart renders the enrollment policy with pvc-backup-enrollment.enabled=false"
fi

want "the enrollment policy resource" "${disabled}" 'kind: MutatingPolicy'
want "the enrollment policy name" "${disabled}" 'name: pvc-backup-enrollment'
want "the fail-closed enrollment policy" "${disabled}" 'failurePolicy: Fail'
want "the claim create rule" "${disabled}" 'operations: ["CREATE"]'
want "the claim resource rule" "${disabled}" 'resources: ["persistentvolumeclaims"]'
want "the exact opt-out" "${disabled}" "object.metadata.annotations['miura.io/auto-enroll'] == 'false'"
want "the absent-versus-empty class distinction" "${disabled}" 'has(object.spec.storageClassName) && object.spec.storageClassName != null'

# The class is resolved from the cluster, named or default, through the CEL resource
# library the admission controller's own client serves.
want "the named class read" "${disabled}" \
  "resource.Get('storage.k8s.io/v1', 'storageclass', '', variables.className)"
want "the class listing" "${disabled}" "resource.List('storage.k8s.io/v1', 'storageclass', '')"

# A claim that omits a class is provisioned through whichever class Kubernetes picks as
# default, so both default annotations count, the newest creationTimestamp wins and equal
# timestamps break by ascending name. A class carrying both annotations is one candidate:
# the candidates are one filtered list over the one listing, not two lists appended.
want "the stable default-class annotation" "${disabled}" \
  "'storageclass.kubernetes.io/is-default-class' in c.metadata.annotations"
want "the stable default-class test" "${disabled}" \
  "c.metadata.annotations['storageclass.kubernetes.io/is-default-class'] == 'true'"
want "the beta default-class annotation" "${disabled}" \
  "'beta.storageclass.kubernetes.io/is-default-class' in c.metadata.annotations"
want "the beta default-class test" "${disabled}" \
  "c.metadata.annotations['beta.storageclass.kubernetes.io/is-default-class'] == 'true'"
want "the newest-class resolution" "${disabled}" \
  'timestamp(d.metadata.creationTimestamp) < timestamp(c.metadata.creationTimestamp)'
want "the creation-timestamp tie break" "${disabled}" \
  'd.metadata.creationTimestamp == c.metadata.creationTimestamp && string(c.metadata.name) <= string(d.metadata.name)'
want "the no-default refusal" "${disabled}" 'size(defaults) == 0 ? null :'
want "the single-winner requirement" "${disabled}" 'size(winners) == 1 ? winners[0] : null'
reject "an exactly-one-default rule" "${disabled}" 'size(defaults) == 1'
reject "timestamp string ordering" "${disabled}" \
  'd.metadata.creationTimestamp < c.metadata.creationTimestamp'
if [[ $(count_fragment "${disabled}" 'classes.filter(') -ne 1 ]]; then
  fail "the default-class selection filters the class list more than once, so a class marked by both annotations is counted twice"
fi
want "the Longhorn provisioner" "${disabled}" "string(class.provisioner) != 'driver.longhorn.io'"
want "the unreadable-class refusal" "${disabled}" \
  "int(string(object.metadata.name) + ' has no storage class this policy can enroll')"
want "the no-provisioner refusal" "${disabled}" \
  "int(string(object.metadata.name) + ' has a storage class with no provisioner')"

# Recurring-job keys are label keys with a `/` in them, so a JSON Patch path has to
# escape it as `~1`; an unescaped path is not a pointer into the label map.
want "the label-source patch" "${disabled}" \
  "path: '/metadata/labels/recurring-job.longhorn.io~1source', value: 'enabled'"
want "the standard-group patch" "${disabled}" \
  "path: '/metadata/labels/recurring-job-group.longhorn.io~1standard', value: 'enabled'"
want "the no-labels-map branch" "${disabled}" \
  "value: {'recurring-job.longhorn.io/source': 'enabled', 'recurring-job-group.longhorn.io/standard': 'enabled'}"
if grep -Fq "'/metadata/labels/recurring-job.longhorn.io/" "${disabled}" ||
  grep -Fq "'/metadata/labels/recurring-job-group.longhorn.io/" "${disabled}"; then
  fail "a JSON Patch path addresses a recurring-job label key without escaping its slash"
fi
if grep -Fq "op: 'replace'" "${disabled}"; then
  fail "the enrollment policy replaces a field instead of adding to it"
fi

# An assignment of any kind - a group, or one specific job - ends automatic enrollment,
# so a claim that pinned one job never has a second one attached to its volume.
want "the existing-assignment check" "${disabled}" \
  "object.metadata.labels.exists(k, (k.startsWith('recurring-job-group.longhorn.io/') || k.startsWith('recurring-job.longhorn.io/')) && k != 'recurring-job.longhorn.io/source')"

# The read the resolution above needs reaches the admission controller by aggregation.
want "the enrollment ClusterRole" "${disabled}" 'kind: ClusterRole'
want "the aggregation label" "${disabled}" 'rbac.kyverno.io/aggregate-to-admission-controller: "true"'
want "the StorageClass grant" "${disabled}" 'resources: ["storageclasses"]'
want "the read-only verbs" "${disabled}" 'verbs: ["get", "list"]'

if [[ ${failures} -gt 0 ]]; then
  printf '%d assertion(s) failed\n' "${failures}" >&2
  exit 1
fi

printf 'the rendered policies carry their contracts\n'
