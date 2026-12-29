#!/usr/bin/env bash
#
# Asserts every fixture in tests/resources against the chart's rendered
# policies. Run it as `bash tests/run.sh` from anywhere in the repository.
#
# Requires helm, kyverno, yq and jq on PATH; HELM and KYVERNO override the
# first two. A rejected or empty policy manifest cannot make this script
# green: every fixture runs with --explain, and a case passes only when the
# CLI reports the expected policy applying, skipping, passing or failing it.

set -euo pipefail

chart_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cases_file=${chart_dir}/tests/cases.yaml
resources_dir=${chart_dir}/tests/resources
helm_bin=${HELM:-helm}
kyverno_bin=${KYVERNO:-kyverno}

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

count_nonblank() {
  awk 'NF { n++ } END { print n + 0 }'
}

# Prints the --explain trace the CLI emits for one policy, over every resource
# in the run. Empty when the run has no section for that policy, which is also
# how a rejected manifest reports.
explain_section() {
  awk -v name="$2" '
    /^Policy:/ { section = ($0 ~ "^Policy:[[:space:]]+" name "[[:space:]]*\\(") }
    section
  ' <<<"$1"
}

section_scope() {
  awk '/^SCOPE[[:space:]]/ { print $2; exit }' <<<"$1"
}

section_verdict() {
  awk '/^VERDICT[[:space:]]/ { print $2; exit }' <<<"$1"
}

section_failed_validations() {
  awk '/^VALIDATION[[:space:]]+FAIL/ { n++ } END { print n + 0 }' <<<"$1"
}

require_tool "${helm_bin}"
require_tool "${kyverno_bin}"
require_tool yq
require_tool jq

policies=${work_dir}/policies.yaml
rendered=${work_dir}/rendered.yaml
cases_json=${work_dir}/cases.json
yq -o=json '.' "${cases_file}" >"${cases_json}"

# cases.yaml is a contract, so a malformed case is an error rather than text to
# match: an unquoted `- key: value` item parses as a mapping, which jq prints as
# a multi-line object, and the substring checks below would then match it line
# by line.
cases_problems=$(jq -r '
  def strings($field):
    if (has($field) | not) then "\($field): missing"
    elif ((.[$field] | type) != "array") then "\($field): expected a list, found \(.[$field] | type)"
    else (.[$field][] | select(type != "string") | "\($field): expected a string, found \(tojson)")
    end;
  def problems:
    if (type != "object") then ["expected a mapping, found \(type)"]
    else [
      (if (has("resource") | not) then "resource: missing"
       elif ((.resource | type) != "string") then "resource: expected a string, found \(.resource | tojson)"
       elif ((.resource | test("^tests/resources/[^/]+\\.yaml$")) | not) then "resource: expected tests/resources/<name>.yaml, found \(.resource | tojson)"
       else empty end),
      (if (has("expect") | not) then "expect: missing"
       elif ((.expect | type) != "string") then "expect: expected a string, found \(.expect | tojson)"
       elif (((.expect == "mutate") or (.expect == "unchanged") or (.expect == "allow") or (.expect == "deny") or (.expect == "unmatched")) | not) then "expect: expected mutate, unchanged, allow, deny or unmatched, found \(.expect | tojson)"
       else empty end),
      (if (has("policy") | not) then "policy: missing"
       elif ((.policy | type) != "string") then "policy: expected a string, found \(.policy | tojson)"
       elif ((.policy | length) == 0) then "policy: expected a policy name, found \"\""
       else empty end),
      strings("notMatched"),
      strings("contains"),
      strings("notContains"),
      strings("mutated"),
      ((keys - ["resource", "expect", "policy", "notMatched", "contains", "notContains", "mutated"]) as $unknown
       | if (($unknown | length) > 0) then "unknown key(s): \($unknown | join(", "))" else empty end)
    ]
    end;
  to_entries[]
  | .key as $index
  | (.value | problems) as $problems
  | select(($problems | length) > 0)
  | "case #\($index + 1) (\(if (.value | type) == "object" then .value.resource // "unnamed" else "unnamed" end)): \($problems | join("; "))"
' "${cases_json}")
if [[ -n ${cases_problems} ]]; then
  printf '%s\n' "${cases_problems}" >&2
  printf 'tests/cases.yaml does not satisfy the fixture schema\n' >&2
  exit 1
fi

"${helm_bin}" template kyverno-policies "${chart_dir}" >"${rendered}"

# The chart also renders the read-only ClusterRole the admission controller's
# StorageClass read is granted by. It is not a policy, the CLI is given only the policy
# documents, and its own shape is asserted by tests/policy-render.sh.
yq 'select(.kind == "MutatingPolicy" or .kind == "ValidatingPolicy")' "${rendered}" >"${policies}"

# yq prints a blank line for a document its filter selects away, so every yq
# result below drops blank lines before it is compared or counted.
mapfile -t policy_names < <(yq -N 'select(.kind != null) | .metadata.name' "${policies}" | awk 'NF')
policy_count=${#policy_names[@]}

# --- rendered policy set ----------------------------------------------------

expected_kinds=$(printf '%s\n' MutatingPolicy MutatingPolicy ValidatingPolicy ValidatingPolicy | sort)
actual_kinds=$(yq -N 'select(.kind != null) | .kind' "${policies}" | awk 'NF' | sort)
if [[ ${actual_kinds} != "${expected_kinds}" ]]; then
  fail "rendered kinds are not two MutatingPolicy plus two ValidatingPolicy: ${actual_kinds//$'\n'/,}"
fi

actual_api_versions=$(yq -N 'select(.kind != null) | .apiVersion' "${policies}" | awk 'NF' | sort -u)
if [[ ${actual_api_versions} != "policies.kyverno.io/v1" ]]; then
  fail "expected every policy on policies.kyverno.io/v1, found: ${actual_api_versions//$'\n'/,}"
fi

# Kyverno 1.20 names the admission and background switches spec.evaluation;
# a manifest using another name is rejected by the CLI and loads no policies.
evaluation=$(yq -N 'select(.kind == "ValidatingPolicy") | [.spec.evaluation.admission.enabled, .spec.evaluation.background.enabled] | join(",")' "${policies}" | awk 'NF')
evaluation_count=$(printf '%s\n' "${evaluation}" | count_nonblank)
if [[ ${evaluation_count} -ne 2 ]]; then
  fail "expected two ValidatingPolicies to declare spec.evaluation, found ${evaluation_count}: ${evaluation//$'\n'/;}"
elif [[ ${evaluation} != $'true,true\ntrue,true' ]]; then
  fail "expected both ValidatingPolicies to enable spec.evaluation admission and background, found: ${evaluation//$'\n'/;}"
fi

# Kyverno derives pod-controller rules from a policy matching pods unless
# spec.autogen.podControllers names the controllers to generate for; the derived
# rules deny resources matchConstraints does not list. The v1 schema declares
# only `controllers`, and Kubernetes prunes any other key from the stored
# policy, which leaves ArgoCD's server-side diff permanently failing.
pods_autogen=$(yq -N -o=json 'select(.kind == "ValidatingPolicy" and .metadata.name == "block-nvidia-direct-access-pods") | .spec.autogen.podControllers' "${policies}" |
  jq -c -s 'map(select(type == "object")) | .[0] // {}')
if [[ ${pods_autogen} != '{"controllers":[]}' ]]; then
  fail "expected block-nvidia-direct-access-pods to render spec.autogen.podControllers as exactly {\"controllers\":[]}, found: '${pods_autogen}'"
fi

# --- per-fixture expectations ----------------------------------------------

mapfile -t fixtures < <(printf '%s\n' "${resources_dir}"/*.yaml)
fixture_count=${#fixtures[@]}

case_count=$(jq 'length' "${cases_json}")
if [[ ${case_count} -ne ${fixture_count} ]]; then
  fail "${case_count} case(s) declared for ${fixture_count} fixture(s); every fixture needs an entry"
fi

declared=$(jq -r '.[].resource' "${cases_json}" | LC_ALL=C sort)
present=$(for fixture in "${fixtures[@]}"; do printf 'tests/resources/%s\n' "${fixture##*/}"; done | LC_ALL=C sort)
if [[ ${declared} != "${present}" ]]; then
  fail "cases.yaml and tests/resources name different fixtures: cases.yaml has [${declared//$'\n'/,}], tests/resources has [${present//$'\n'/,}]"
fi

applied_re='Applying ([0-9]+) policy rule\(s\) to ([0-9]+) resource\(s\)'
summary_re='pass: ([0-9]+), fail: ([0-9]+), warn: ([0-9]+), error: ([0-9]+), skip: ([0-9]+)'

index=0
while [[ ${index} -lt ${case_count} ]]; do
  resource=$(jq -r ".[${index}].resource" "${cases_json}")
  expect=$(jq -r ".[${index}].expect" "${cases_json}")
  policy=$(jq -r ".[${index}].policy" "${cases_json}")
  mapfile -t not_matched < <(jq -r ".[${index}].notMatched[]" "${cases_json}")
  mapfile -t contains < <(jq -r ".[${index}].contains[]" "${cases_json}")
  mapfile -t not_contains < <(jq -r ".[${index}].notContains[]" "${cases_json}")
  mapfile -t mutated < <(jq -r ".[${index}].mutated[]" "${cases_json}")

  if [[ " ${policy_names[*]} " != *" ${policy} "* ]]; then
    fail "${resource}: case names policy ${policy}, which the chart does not render"
  fi

  out=""
  status=0
  out=$("${kyverno_bin}" apply "${policies}" --resource "${chart_dir}/${resource}" --explain 2>&1) || status=$?

  # The `Applying N policy rule(s)` header counts the policies the CLI loaded,
  # not the ones that matched, so it only ever proves the set loaded.
  loaded=""
  loaded_resources=""
  if [[ ${out} =~ ${applied_re} ]]; then
    loaded=${BASH_REMATCH[1]}
    loaded_resources=${BASH_REMATCH[2]}
  fi
  if [[ -z ${loaded} ]]; then
    fail "${resource}: no 'Applying N policy rule(s)' line in the CLI output"
  else
    if [[ ${loaded} -lt ${policy_count} ]]; then
      fail "${resource}: the CLI loaded ${loaded} policy rule(s) of ${policy_count} rendered policies; a rejected manifest loads none"
    fi
    if [[ ${loaded_resources} -ne 1 ]]; then
      fail "${resource}: the CLI loaded ${loaded_resources} resource(s), expected 1"
    fi
  fi

  failed=""
  warned=""
  errored=""
  if [[ ${out} =~ ${summary_re} ]]; then
    failed=${BASH_REMATCH[2]}
    warned=${BASH_REMATCH[3]}
    errored=${BASH_REMATCH[4]}
  else
    fail "${resource}: no 'pass:/fail:' summary in the CLI output"
  fi

  section=$(explain_section "${out}" "${policy}")
  scope=$(section_scope "${section}")
  verdict=$(section_verdict "${section}")
  if [[ -z ${section} ]]; then
    fail "${resource}: --explain trace has no section for ${policy}, which did not load"
  fi

  case "${expect}" in
  deny)
    if [[ ${status} -eq 0 ]]; then
      fail "${resource}: expected a non-zero exit, got 0"
    fi
    if [[ -n ${section} && ${scope} != applied ]]; then
      fail "${resource}: ${policy} scope is '${scope}', expected 'applied'"
    fi
    if [[ -n ${section} && ${verdict} != FAIL ]]; then
      fail "${resource}: ${policy} verdict is '${verdict}', expected 'FAIL'"
    fi
    if [[ -n ${section} && $(section_failed_validations "${section}") -lt 1 ]]; then
      fail "${resource}: ${policy} reports no failing validation"
    fi
    if [[ -n ${failed} && ${failed} -lt 1 ]]; then
      fail "${resource}: expected at least one failed validation, got fail: ${failed}"
    fi
    if [[ -n ${errored} && ${errored} -ne 0 ]]; then
      fail "${resource}: expected error: 0, got ${errored}"
    fi
    ;;
  allow)
    if [[ ${status} -ne 0 ]]; then
      fail "${resource}: expected exit 0, got ${status}"
    fi
    if [[ -n ${section} && ${scope} != applied ]]; then
      fail "${resource}: ${policy} scope is '${scope}', expected 'applied'"
    fi
    if [[ -n ${section} && ${verdict} != PASS ]]; then
      fail "${resource}: ${policy} verdict is '${verdict}', expected 'PASS'"
    fi
    if [[ -n ${failed} && ${failed} -ne 0 ]]; then
      fail "${resource}: expected fail: 0, got ${failed}"
    fi
    if [[ -n ${errored} && ${errored} -ne 0 ]]; then
      fail "${resource}: expected error: 0, got ${errored}"
    fi
    ;;
  mutate | unchanged)
    if [[ ${status} -ne 0 ]]; then
      fail "${resource}: expected exit 0, got ${status}"
    fi
    if [[ -n ${section} && ${scope} != applied ]]; then
      fail "${resource}: ${policy} scope is '${scope}', expected 'applied'"
    fi
    if [[ -n ${section} && ${verdict} != PASS && ${verdict} != SKIP ]]; then
      fail "${resource}: ${policy} verdict is '${verdict}', expected 'PASS' or 'SKIP'"
    fi
    if [[ -n ${failed} && ${failed} -ne 0 ]]; then
      fail "${resource}: expected fail: 0, got ${failed}"
    fi
    if [[ -n ${errored} && ${errored} -ne 0 ]]; then
      fail "${resource}: expected error: 0, got ${errored}"
    fi
    ;;
  unmatched)
    if [[ ${status} -ne 0 ]]; then
      fail "${resource}: expected exit 0, got ${status}"
    fi
    if [[ -n ${section} && ${scope} != skipped ]]; then
      fail "${resource}: ${policy} scope is '${scope}', expected 'skipped'"
    fi
    if [[ -n ${section} && ${verdict} != SKIP ]]; then
      fail "${resource}: ${policy} verdict is '${verdict}', expected 'SKIP'"
    fi
    for other in ${not_matched[@]+"${not_matched[@]}"}; do
      other_section=$(explain_section "${out}" "${other}")
      other_scope=$(section_scope "${other_section}")
      if [[ -z ${other_section} ]]; then
        fail "${resource}: --explain trace has no section for ${other}, which did not load"
      elif [[ ${other_scope} != skipped ]]; then
        fail "${resource}: ${other} scope is '${other_scope}', expected 'skipped'"
      fi
    done
    if [[ ${out} == *"VALIDATION FAIL"* ]]; then
      fail "${resource}: a validation failed although no policy matches the resource"
    fi
    if [[ -n ${failed} && ${failed} -ne 0 ]]; then
      fail "${resource}: expected fail: 0, got ${failed}"
    fi
    if [[ -n ${warned} && ${warned} -ne 0 ]]; then
      fail "${resource}: expected warn: 0, got ${warned}"
    fi
    if [[ -n ${errored} && ${errored} -ne 0 ]]; then
      fail "${resource}: expected error: 0, got ${errored}"
    fi
    ;;
  *)
    fail "${resource}: unknown expectation '${expect}'"
    ;;
  esac

  if [[ ${expect} == mutate && ${out} != *"policy ${policy} applied to /"* ]]; then
    fail "${resource}: no 'policy ${policy} applied to /' line, so ${policy} applied no patch"
  fi

  for needle in ${contains[@]+"${contains[@]}"}; do
    if [[ ${out} != *"${needle}"* ]]; then
      fail "${resource}: CLI output is missing '${needle}'"
    fi
  done
  for needle in ${not_contains[@]+"${not_contains[@]}"}; do
    if [[ ${out} == *"${needle}"* ]]; then
      fail "${resource}: CLI output unexpectedly carries '${needle}'"
    fi
  done

  if [[ ${#mutated[@]} -gt 0 ]]; then
    block=${work_dir}/mutated.yaml
    printf '%s\n' "${out}" |
      awk '/^policy .* applied to \//{copy = 1; next} copy && /^---$/{exit} copy{print}' >"${block}"
    if [[ ! -s ${block} ]]; then
      fail "${resource}: no mutated resource block in the CLI output"
    fi
    for expression in ${mutated[@]+"${mutated[@]}"}; do
      if [[ $(yq "${expression}" "${block}") != true ]]; then
        fail "${resource}: mutated resource does not satisfy ${expression}"
      fi
    done
  fi

  index=$((index + 1))
done

# --- whole-set control run --------------------------------------------------

# One invocation over every fixture: every rendered policy must match at least
# one fixture, all fixtures must load, and the run must exit non-zero. A
# rejected manifest loads zero policies and fails all three checks.
all_status=0
all_out=$("${kyverno_bin}" apply "${policies}" --resource "${resources_dir}" --explain 2>&1) || all_status=$?
if [[ ${all_out} =~ ${applied_re} ]]; then
  all_loaded=${BASH_REMATCH[1]}
  all_resources=${BASH_REMATCH[2]}
else
  all_loaded=0
  all_resources=0
fi
if [[ ${all_loaded} -lt ${policy_count} ]]; then
  fail "control run loaded ${all_loaded} policy rule(s) of ${policy_count} rendered policies; a rejected or empty manifest reports this way"
fi
if [[ ${all_resources} -ne ${fixture_count} ]]; then
  fail "control run loaded ${all_resources} resource(s) from ${resources_dir}, expected ${fixture_count}"
fi
if [[ ${all_status} -eq 0 ]]; then
  fail "control run exited 0 although the deny fixtures are in the set"
fi
for name in ${policy_names[@]+"${policy_names[@]}"}; do
  matched=$(explain_section "${all_out}" "${name}" |
    awk '/^SCOPE[[:space:]]+applied/ { n++ } END { print n + 0 }')
  if [[ ${matched} -lt 1 ]]; then
    fail "control run: ${name} matched no fixture in ${resources_dir}"
  fi
done

if [[ ${failures} -gt 0 ]]; then
  printf '%d check(s) failed\n' "${failures}" >&2
  exit 1
fi
printf 'all %d cases passed\n' "${case_count}"
