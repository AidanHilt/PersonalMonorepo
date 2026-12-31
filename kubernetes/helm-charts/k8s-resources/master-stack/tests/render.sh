#!/bin/bash
# Render checks for master-stack's Application templates: every Application
# the chart generates -- templates/main.yaml top-level and dependentApps,
# templates/multihost.yaml top-level and dependentApps -- carries the shared
# sync retry policy alongside its existing automated/selfHeal sync options.
# `helm lint` cannot cover that, because the chart's default values enable
# nothing. Run from the repo root:
#
#   bash kubernetes/helm-charts/k8s-resources/master-stack/tests/render.sh
set -o errexit
set -o nounset
set -o pipefail

chart_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
work_dir="$(mktemp -d)"
trap 'rm -rf -- "$work_dir"' EXIT

failures=0

fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
}

# Expected spec.syncPolicy fragments, indented as rendered: syncPolicy's own
# keys sit four spaces in, their children six.
retry_block='    retry:
      limit: 20
      refresh: true
      backoff:
        duration: 5s
        factor: 2
        maxDuration: 5m'

automated_block='    automated:
      prune: true
      selfHeal: true
    retry:'

sync_option='      - CreateNamespace=true'

# extract_app <name>: the rendered Application document for <name>, from its
# own `---` separator to the next one. Documents are matched on the metadata
# name only -- quotes stripped, since the multihost Applications render their
# name quoted -- so a releaseName or an ignoreDifferences entry cannot match.
extract_app() {
  awk -v header="  name: $1" '
    function flush() {
      if (matched) {
        print buf
      }
    }
    /^---/ {
      flush()
      buf = ""
      matched = 0
      next
    }
    {
      buf = (buf == "" ? $0 : buf "\n" $0)
      line = $0
      gsub(/"/, "", line)
      if (line == header) {
        matched = 1
      }
    }
    END { flush() }
  ' "$work_dir/rendered.yaml"
}

check_app() {
  local app="$1"
  local doc
  doc="$(extract_app "$app")"
  if [[ -z "$doc" ]]; then
    fail "$app: not rendered"
    return
  fi
  [[ "$doc" == *"$retry_block"* ]] || fail "$app: missing the shared sync retry policy"
  [[ "$doc" == *"$automated_block"* ]] || fail "$app: automated prune/selfHeal no longer precedes retry"
  [[ "$doc" == *"$sync_option"* ]] || fail "$app: lost the CreateNamespace sync option"
  printf 'checked %s\n' "$app"
}

helm dependency build "$chart_dir" >/dev/null
helm template master-stack "$chart_dir" \
  --set audiobookshelf.enabled=true \
  --set hashi-vault.enabled=true \
  --set homepage.enabled=true \
  >"$work_dir/rendered.yaml"

# Coverage: two Applications from main.yaml (a top-level gitPath chart, plus
# hashi-vault and the two dependentApps it carries) and two from
# multihost.yaml (homepage, plus its homepage-config dependentApp rendered
# once per hostname).
for app in \
  audiobookshelf \
  hashi-vault \
  vault-secrets-operator \
  vault-config \
  homepage-localhost \
  homepage-config-localhost; do
  check_app "$app"
done

applications="$(grep -c '^kind: Application$' "$work_dir/rendered.yaml" || true)"
retry_blocks="$(grep -c '^    retry:$' "$work_dir/rendered.yaml" || true)"
if [[ "$applications" -ne 6 || "$retry_blocks" -ne "$applications" ]]; then
  fail "expected 6 Applications with one retry block each, rendered $applications Applications with $retry_blocks retry blocks"
fi

if [[ "$failures" -ne 0 ]]; then
  printf '%s render check(s) failed\n' "$failures" >&2
  exit 1
fi

printf 'all %s rendered Applications carry the shared sync retry policy\n' "$applications"
