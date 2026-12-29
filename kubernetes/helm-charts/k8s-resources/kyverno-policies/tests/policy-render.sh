#!/usr/bin/env bash
#
# Asserts the `pvc-auto-restore` policy's rendered contract: what the chart emits
# with `pvc-auto-restore.enabled` true, and that it emits no policy without it.
# Run it as `bash tests/policy-render.sh` from anywhere in the repository.
#
# Helm is the only tool it needs, and it never executes the expression: no fresh,
# restore, non-200 or bypass answer is exercised here. Only a Kyverno API server
# checks a MutatingPolicy's expression, and only a cluster with the Function
# running answers it. See "PVC auto-restore contract" in ../README.md for what is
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

require_tool "${helm_bin}"

enabled=${work_dir}/enabled.yaml
disabled=${work_dir}/disabled.yaml

"${helm_bin}" template kyverno-policies "${chart_dir}" \
  --set pvc-auto-restore.enabled=true >"${enabled}"
"${helm_bin}" template kyverno-policies "${chart_dir}" >"${disabled}"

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

if [[ ${failures} -gt 0 ]]; then
  printf '%d assertion(s) failed\n' "${failures}" >&2
  exit 1
fi

printf 'the rendered pvc-auto-restore policy carries its contract\n'
