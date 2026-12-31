#!/usr/bin/env bash
#
# Asserts the rendered environment-root, bucket-init and recurring-job contracts of the rclone-bridge
# chart, and that the chart labels no claim of its own. Run it as `bash tests/render.sh` from anywhere in
# the repository.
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

# doc_with writes the YAML documents of a render that carry a fragment to a file, so an assertion can be
# scoped to one object ("the backup plane's Deployment") instead of to the whole release. Documents are
# separated by a `---` line; each plane's Deployment is addressed by the SigV4 key only that plane's main
# container reads.
doc_with() {
  local fragment="$1" document="$2" out="$3"
  awk -v fragment="${fragment}" '
    function flush() { if (index(buf, fragment) > 0) printf "%s\n", buf }
    /^---[[:space:]]*$/ { flush(); buf = ""; next }
    { buf = buf $0 "\n" }
    END { flush() }
  ' <"${document}" >"${out}"
}

# before asserts that one fragment of a document is rendered earlier than another, which is how the
# script's own ordering contracts (credentials before use, root before its buckets) are pinned.
before() {
  local first="$1" second="$2" document="$3" description="$4" text
  text=$(normalize "${document}")
  if [[ "${text}" != *"${first}"*"${second}"* ]]; then
    fail "${description}"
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

# The chart ships no root, so every render here names one explicitly rather than depending on a
# value of the chart's own.
root=render-test

"${helm_bin}" template rclone-bridge "${chart_dir}" --namespace backup \
  --set "rcloneBridge.root=${root}" >"${defaults}"
strip_comments "${defaults}" >"${defaults_objects}"

# Both planes serve `<remote>:<root>` and nothing less: the bucket names the consumers dial stay their
# own (`s3://longhorn-backups@local/` is now `<root>/longhorn-backups` in Drive), and the remote's top
# level is served to no environment. The rendered argument needs no quoting once a root follows the
# colon, so this counts the two plane arguments by their whole line.
if [[ "$(grep -c -- "^ *- gdrive:${root}$" "${defaults_objects}")" -ne 2 ]]; then
  fail "both planes do not serve the remote rooted at the environment root"
fi
reject "an unrooted serve argument" "${defaults_objects}" '"gdrive:"'

# Bucket init is an initContainer of the BACKUP plane and creates the root itself plus one
# `<root>/<bucket>` per consumer below it, because a bucket outside the root is outside what the planes
# expose. The data plane must not carry it: its own claim is what the fail-closed restore decision refuses
# while the Longhorn bucket is missing, so making its start depend on bucket init would re-create the
# bootstrap cycle the backup-plane placement exists to break.
backup_doc=${work_dir}/backup-plane.yaml
data_doc=${work_dir}/data-plane.yaml
doc_with 'key: authKeyBackupPlane' "${defaults}" "${backup_doc}"
doc_with 'key: authKeyDataPlane' "${defaults}" "${data_doc}"
if [[ ! -s "${backup_doc}" || ! -s "${data_doc}" ]]; then
  fail "the two planes could not be told apart in the render"
fi

want "the backup plane's bucket-init init container" "${backup_doc}" "- name: bucket-init"
reject "a data-plane bucket-init init container" "${data_doc}" "- name: bucket-init"
# The existing config seeding init container is unchanged in both planes; bucket-init re-seeds the same
# working copy itself, so the pair is correct in either render order.
want "the data plane's config seeding" "${data_doc}" "- name: config-init"
want "the backup plane's config seeding" "${backup_doc}" "- name: config-init"
want "the bucket-init credential seeding" "${backup_doc}" "cp /config-ro/rclone.conf /config/rclone.conf"
want "the bucket-init credential guard" "${backup_doc}" "no rclone.conf in /config or /config-ro"
want "the bucket-init remote access against the working copy" "${backup_doc}" "--config /config/rclone.conf"
# Credentials before use: no rclone call renders ahead of the seed it needs.
before "cp /config-ro/rclone.conf /config/rclone.conf" "--config /config/rclone.conf" \
  "a rclone call is rendered before the config is seeded"

want "the bucket-init init container's root creation" "${backup_doc}" "root_path=\"gdrive:${root}\""
for bucket in longhorn-backups cnpg-backups; do
  want "the ${bucket} bucket below the environment root" "${backup_doc}" "gdrive:${root}/${bucket}"
done
before "root_path=\"gdrive:${root}\"" "for path in \"gdrive:${root}/longhorn-backups\"" \
  "the buckets are created before the environment root they live below"

# No post-sync hook and no Job: bucket init is a pod-start precondition now, and a hook that a failed sync
# never reaches is exactly what it replaced.
if [[ "$(grep -c '^kind: Job' "${defaults_objects}")" -ne 0 ]]; then
  fail "the chart still renders a Job"
fi
reject "a helm hook annotation" "${defaults_objects}" 'helm.sh/hook'

# Disabling it removes the container and its mounts from the release, and leaves both planes starting.
disabled=${work_dir}/bucket-init-disabled.yaml
disabled_objects=${work_dir}/bucket-init-disabled-objects.yaml
"${helm_bin}" template rclone-bridge "${chart_dir}" --namespace backup \
  --set "rcloneBridge.root=${root}" \
  --set rcloneBridge.bucketInit.enabled=false >"${disabled}"
strip_comments "${disabled}" >"${disabled_objects}"
disabled_backup_doc=${work_dir}/backup-plane-disabled.yaml
doc_with 'key: authKeyBackupPlane' "${disabled_objects}" "${disabled_backup_doc}"
if [[ ! -s "${disabled_backup_doc}" ]]; then
  fail "the backup plane does not render with bucket init disabled"
fi
reject "the disabled bucket-init init container" "${disabled_backup_doc}" "- name: bucket-init"
reject "a disabled bucket-init remote path" "${disabled_backup_doc}" "root_path="
want "the backup plane's config seeding beside it" "${disabled_backup_doc}" "- name: config-init"

# The root is required and has to be a single safe path component: an omitted, empty, traversal or
# multi-component one has to fail the render rather than serve something plausible, and the chart
# ships no value for it at all - a root defaulted in the chart would be one directory shared by every
# environment. `helm lint` renders these same rootless values and reports the template failure as an
# info line rather than a lint error, so this script is what pins the requirement down.
expect_render_failure() {
  local description="$1"
  shift
  if "${helm_bin}" template rclone-bridge "${chart_dir}" --namespace backup "$@" >/dev/null 2>&1; then
    fail "${description} renders"
  fi
}

expect_render_failure "an omitted environment root"
expect_render_failure "an explicitly empty environment root" --set rcloneBridge.root=
expect_render_failure "a traversal environment root" --set rcloneBridge.root=..
expect_render_failure "a nested environment root" --set rcloneBridge.root=env/nested
expect_render_failure "an escaped environment root" --set rcloneBridge.root=./
expect_render_failure "a dot-prefixed environment root" --set rcloneBridge.root=.hidden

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
  --set "rcloneBridge.root=${root}" \
  --set longhornRecurringJobs.groups.frequent.enabled=false >"${one_group}"
strip_comments "${one_group}" >"${one_group_objects}"
if [[ "$(grep -c '^kind: RecurringJob' "${one_group}")" -ne 1 ]]; then
  fail "disabling the frequent group does not leave exactly one RecurringJob"
fi
reject "the disabled frequent job" "${one_group_objects}" 'longhorn-backup-frequent'
want "the standard job beside it" "${one_group_objects}" 'name: longhorn-backup-standard'

none=${work_dir}/none.yaml
"${helm_bin}" template rclone-bridge "${chart_dir}" --namespace backup \
  --set "rcloneBridge.root=${root}" \
  --set longhornRecurringJobs.enabled=false >"${none}"
if [[ "$(grep -c '^kind: RecurringJob' "${none}")" -ne 0 ]]; then
  fail "disabling the recurring jobs still renders a RecurringJob"
fi

# Nothing here labels a claim. Coverage is opt-in per claim, and the labels (plus the
# `recurring-job.longhorn.io/source` marker they need to reach the volume) are written by whoever
# creates the claim, never by this chart - the SeaweedFS cache claim above all.
reject "an automatic group label" "${defaults_objects}" 'recurring-job-group.longhorn.io/'
reject "an automatic recurring-job label" "${defaults_objects}" 'recurring-job.longhorn.io/'

# Enrollment reads the RecurringJobs in Longhorn's own namespace to resolve a volume's
# recurring-job labels to the job that backs it up, so that read is one named,
# read-only Role there: never a cluster-wide job permission, and nothing that could
# write a job.
recurring_doc=${work_dir}/recurring-jobs.yaml
doc_with 'recurringjobs' "${defaults_objects}" "${recurring_doc}"
if [[ ! -s "${recurring_doc}" ]]; then
  fail "the scanner's RecurringJob read rule is missing from the render"
fi
want "the RecurringJob read rule's object" "${recurring_doc}" \
  'kind: Role metadata: name: rclone-bridge-restore-scanner-recurring-jobs namespace: longhorn-system'
want "the RecurringJob read rule's verbs" "${recurring_doc}" \
  '- apiGroups: - longhorn.io resources: - recurringjobs verbs: - get - list'
reject "a write verb on the RecurringJob read rule" "${recurring_doc}" 'patch'

if [[ ${failures} -gt 0 ]]; then
  printf '%d assertion(s) failed\n' "${failures}" >&2
  exit 1
fi

printf 'the rendered rclone-bridge chart carries its environment-root, bucket-init and recurring-job contracts\n'
