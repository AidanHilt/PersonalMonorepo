#!/usr/bin/env bash
#
# Asserts the rendered recurring-job contract of the rclone-bridge chart, and that the chart labels
# no claim of its own. Run it as `bash tests/render.sh` from anywhere in the repository.
#
# Helm is the only tool it needs. What Longhorn does with a claim's recurring-job labels at runtime
# is not observable from a template, so nothing here asserts it: see ../README.md, "Opting a volume
# in", for the claim-to-volume sync marker those labels need.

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

# Rendered manifests keep the templates' own comment lines, and those comments discuss the very
# labels the assertions below look for. Comments are stripped first so every assertion is about an
# object and never about prose.
strip_comments() {
  grep -v -E '^[[:space:]]*#' <"$1" || true
}

# One folded block scalar is one expression once YAML parses it, so the remaining text is compared
# with its whitespace runs collapsed.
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

# The chart's bundled `common` dependency lands in the chart's (gitignored) charts/ directory, which
# a fresh checkout does not have. `build` resolves the existing Chart.lock and never rewrites it.
if ! compgen -G "${chart_dir}/charts/common*" >/dev/null; then
  if ! "${helm_bin}" dependency build "${chart_dir}" >/dev/null; then
    printf 'the rclone-bridge chart dependencies could not be built\n' >&2
    exit 1
  fi
fi

defaults=${work_dir}/defaults.yaml
defaults_objects=${work_dir}/defaults-objects.yaml

"${helm_bin}" template rclone-bridge "${chart_dir}" --namespace backup >"${defaults}"
strip_comments "${defaults}" >"${defaults_objects}"

# One backup job per group, and the job's name derived from the group it serves in both places it
# appears (`metadata.name` and Longhorn 1.8's required `spec.name`), so a job name can never drift
# from the label a claim has to carry.
if [[ "$(grep -c '^kind: RecurringJob' "${defaults}")" -ne 2 ]]; then
  fail "the chart does not render exactly two RecurringJobs"
fi
for group in standard frequent; do
  if [[ "$(grep -c "^  name: longhorn-backup-${group}$" "${defaults_objects}")" -ne 2 ]]; then
    fail "the ${group} job is not rendered as longhorn-backup-${group} in both name fields"
  fi
  want "the ${group} job's group selector" "${defaults_objects}" "groups: - \"${group}\""
done
if [[ "$(grep -c '^  task: backup$' "${defaults_objects}")" -ne 2 ]]; then
  fail "the rendered jobs are not both backup jobs"
fi
# One volume at a time per group, so a tick cannot stampede the cache-less backup plane.
if [[ "$(grep -c '^  concurrency: 1$' "${defaults_objects}")" -ne 2 ]]; then
  fail "the rendered jobs do not both run with concurrency 1"
fi

# The chart's own default cadence and retention, which a cluster overrides in its master-stack
# entry rather than here.
want "the standard cadence" "${defaults_objects}" 'cron: "0 2 * * *"'
want "the standard retention" "${defaults_objects}" 'retain: 14'
want "the frequent cadence" "${defaults_objects}" 'cron: "0 */4 * * *"'
want "the frequent retention" "${defaults_objects}" 'retain: 7'

# Group enablement is the only knob that removes a job, and the group name is the label a claim
# carries: dropping one group must not disturb the other.
one_group=${work_dir}/one-group.yaml
one_group_objects=${work_dir}/one-group-objects.yaml
"${helm_bin}" template rclone-bridge "${chart_dir}" --namespace backup \
  --set longhornRecurringJobs.groups.frequent.enabled=false >"${one_group}"
strip_comments "${one_group}" >"${one_group_objects}"
if [[ "$(grep -c '^kind: RecurringJob' "${one_group}")" -ne 1 ]]; then
  fail "disabling the frequent group does not leave exactly one RecurringJob"
fi
reject "the disabled frequent job" "${one_group_objects}" 'longhorn-backup-frequent'
want "the standard job beside it" "${one_group_objects}" 'name: longhorn-backup-standard'

none=${work_dir}/none.yaml
"${helm_bin}" template rclone-bridge "${chart_dir}" --namespace backup \
  --set longhornRecurringJobs.enabled=false >"${none}"
if [[ "$(grep -c '^kind: RecurringJob' "${none}")" -ne 0 ]]; then
  fail "disabling the recurring jobs still renders a RecurringJob"
fi

# Nothing here labels a claim. Coverage is opt-in per claim, and the labels (plus the
# `recurring-job.longhorn.io/source` marker they need to reach the volume) are written by whoever
# creates the claim, never by this chart - the SeaweedFS cache claim above all.
reject "an automatic group label" "${defaults_objects}" 'recurring-job-group.longhorn.io/'
reject "an automatic recurring-job label" "${defaults_objects}" 'recurring-job.longhorn.io/'

if [[ ${failures} -gt 0 ]]; then
  printf '%d assertion(s) failed\n' "${failures}" >&2
  exit 1
fi

printf 'the rendered rclone-bridge chart carries its recurring-job contract\n'
