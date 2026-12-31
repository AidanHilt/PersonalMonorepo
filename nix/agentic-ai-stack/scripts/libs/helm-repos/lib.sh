#include stack-paths

HELM_HOME_ROOT="/tmp/pi-helm"
HELM_CONFIG_HOME="$HELM_HOME_ROOT/config"
HELM_CACHE_HOME="$HELM_HOME_ROOT/cache"
HELM_DATA_HOME="$HELM_HOME_ROOT/data"
HELM_REPOSITORY_CONFIG="$HELM_CONFIG_HOME/repositories.yaml"

# shellcheck disable=SC2034 # read by the scripts that source this library
HELM_CHARTS_DIR="$PERSONAL_MONOREPO_LOCATION/kubernetes/helm-charts"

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
