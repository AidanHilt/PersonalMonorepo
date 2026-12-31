#include stack-paths

# helm chart-repository seeding (HELM_*).
#
# helm will not build a chart's dependencies unless every http(s):// repository
# URL its Chart.lock names has an entry in helm's repositories.yaml, which a
# fresh sandbox has none of. Rather than a remembered `helm repo add` per chart,
# the helpers below derive the definitions from the repository's own Chart.lock
# files, once per session, at launch.
#
# helm's config, cache and data dirs plus the repositories.yaml the launcher
# seeds: helm derives them from $HOME and insists on writing its config and
# index cache, which the sandbox's pi-owned home cannot usefully hold. Pinned to
# one fixed, shared pi-owned scratch root under /tmp instead. Both base profiles
# carry the SAME four values in `environment.set_vars`, injected after nono's
# allow_vars filtering, so the launcher neither exports nor allow-lists them.
# NOT overridable via env.
HELM_HOME_ROOT="/tmp/pi-helm"
HELM_CONFIG_HOME="$HELM_HOME_ROOT/config"
HELM_CACHE_HOME="$HELM_HOME_ROOT/cache"
HELM_DATA_HOME="$HELM_HOME_ROOT/data"
HELM_REPOSITORY_CONFIG="$HELM_CONFIG_HOME/repositories.yaml"

# This repository's helm charts, scanned at launch for Chart.lock files so
# helm_seed_repositories can derive the repository definitions those charts
# need.
# shellcheck disable=SC2034 # read by the scripts that source this library
HELM_CHARTS_DIR="$PERSONAL_MONOREPO_LOCATION/kubernetes/helm-charts"

# helm_repository_slug URL: the helm repo NAME used for URL. helm resolves a
# Chart.lock dependency by URL, never by repo name, so the name only has to be
# a stable, unique label: every run of non-alphanumeric characters collapsed
# into one "-".
# shellcheck disable=SC2329
helm_repository_slug() {
  local url="${1:?helm_repository_slug requires a URL}"
  local slug="${url#*://}"
  slug="${slug%%\?*}"
  slug="${slug%%#*}"
  slug="$(printf '%s\n' "$slug" | tr -c 'A-Za-z0-9' '-' | tr -s '-')"
  slug="${slug#-}"
  slug="${slug%-}"
  printf '%s\n' "$slug"
}

# helm_repositories_yaml CHARTS_DIR: a complete helm repositories.yaml
# covering every http(s):// chart repository named by a Chart.lock under
# CHARTS_DIR. Deduped by URL with trailing slashes normalized, in first-seen
# order over a path-sorted scan, with a fixed `generated` timestamp so repeated
# runs are byte-identical.
#
# `file://` and `oci://` dependencies are skipped: helm resolves both directly
# and neither is looked up in repositories.yaml. A missing CHARTS_DIR prints an
# empty document rather than failing the launch.
# shellcheck disable=SC2329
helm_repositories_yaml() {
  local charts_dir="${1:?helm_repositories_yaml requires a CHARTS_DIR}"
  local -a urls=()
  local seen=" " lock_file lock_url url key
  printf 'apiVersion: ""\n'
  printf 'generated: "1970-01-01T00:00:00Z"\n'
  if [ -d "$charts_dir" ]; then
    while IFS= read -r lock_file; do
      [ -n "$lock_file" ] || continue
      while IFS= read -r lock_url; do
        [ -n "$lock_url" ] || continue
        lock_url="${lock_url#\"}"
        lock_url="${lock_url%\"}"
        case "$lock_url" in
        http://* | https://*) ;;
        *) continue ;;
        esac
        key="$lock_url"
        while [ "${key%/}" != "$key" ]; do
          key="${key%/}"
        done
        case "$seen" in
        *" $key "*) continue ;;
        esac
        seen="$seen$key "
        urls+=("$lock_url")
      done < <(awk '/^[[:space:]]*repository:/ { print $2 }' "$lock_file")
    done < <(find "$charts_dir" -type f -name Chart.lock | sort)
  fi
  if [ "${#urls[@]}" -eq 0 ]; then
    printf 'repositories: []\n'
    return 0
  fi
  printf 'repositories:\n'
  for url in "${urls[@]}"; do
    printf -- '- name: %s\n  url: %s\n' "$(helm_repository_slug "$url")" "$url"
  done
}

# helm_seed_repositories CHARTS_DIR: create helm's pi-owned config/cache/data
# dirs and, if $HELM_REPOSITORY_CONFIG does not exist yet, seed it from
# helm_repositories_yaml CHARTS_DIR. Idempotent and non-destructive: an existing
# repositories.yaml -- including one the agent extended with `helm repo add` --
# is left exactly as it is.
# shellcheck disable=SC2329
helm_seed_repositories() {
  local charts_dir="${1:?helm_seed_repositories requires a CHARTS_DIR}"
  sudo -u pi mkdir -p "$HELM_CONFIG_HOME" "$HELM_CACHE_HOME" "$HELM_DATA_HOME"
  if sudo -u pi test -e "$HELM_REPOSITORY_CONFIG"; then
    return 0
  fi
  helm_repositories_yaml "$charts_dir" | sudo -u pi tee "$HELM_REPOSITORY_CONFIG" >/dev/null
  echo "==> seeded $HELM_REPOSITORY_CONFIG from $charts_dir (helm repo definitions for this repository's charts)." >&2
}
