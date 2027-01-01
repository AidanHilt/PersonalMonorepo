#!/usr/bin/env bash
set -e

if [ ! -d /nix ]; then
  curl --proto '=https' --tlsv1.2 -sSf -L https://nixos.org/nix/install | sh -s -- --daemon
fi

if [ ! -d /opt/homebrew ]; then
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
fi

repo_owner="AidanHilt"
repo_name="PersonalMonorepo"
flake_dir="nix/mono-flake"
hosts_path="$flake_dir/machines/aarch64-darwin"
branch="${1:-main}"

hostnames_raw=$(/usr/bin/curl -fsS "https://api.github.com/repos/$repo_owner/$repo_name/contents/$hosts_path?ref=$branch" |
  /usr/bin/jq -r 'if type != "array" then error("unexpected GitHub API response") else .[] | select(.type=="dir") | .name end') || {
  echo "Error: failed to fetch repository contents from GitHub" >&2
  exit 1
}

hostnames=()
while IFS= read -r hostname; do
  if [ -n "$hostname" ]; then
    hostnames+=("$hostname")
  fi
done <<<"$hostnames_raw"

if [ ${#hostnames[@]} -eq 0 ]; then
  echo "Error: no hostnames found under $hosts_path on branch $branch" >&2
  exit 1
fi

host_count=${#hostnames[@]}

echo "Available hostnames:"
i=1
for hostname in "${hostnames[@]}"; do
  echo "${i}) ${hostname}"
  i=$((i + 1))
done

selected_hostname=""
while [ -z "$selected_hostname" ]; do
  printf '\nSelect hostname (1-%d): ' "$host_count"

  if ! read -r selection; then
    printf '\n' >&2
    echo "Error: no hostname selected" >&2
    exit 1
  fi

  case "$selection" in
  '' | *[!0-9]*)
    echo "Invalid selection. Please enter a number between 1 and $host_count" >&2
    ;;
  *)
    if [ "$selection" -ge 1 ] && [ "$selection" -le "$host_count" ]; then
      selected_hostname="${hostnames[$((selection - 1))]}"
    else
      echo "Invalid selection. Please enter a number between 1 and $host_count" >&2
    fi
    ;;
  esac
done

printf '\nYou selected: %s\n' "$selected_hostname"

if [ -f /etc/auto_master ]; then
  /usr/bin/sudo /bin/mv /etc/auto_master /etc/auto_master.before-nix-darwin
fi

if [ ! -d "$HOME/Library/Application Support/Firefox" ]; then
  /bin/mkdir "$HOME/Library/Application Support/Firefox"
fi

if [ ! -f "$HOME/Library/Application Support/Firefox/profiles.ini" ]; then
  /usr/bin/touch "$HOME/Library/Application Support/Firefox/profiles.ini"
fi

/usr/bin/sudo /nix/var/nix/profiles/default/bin/nix run nix-darwin#darwin-rebuild -- switch --flake "github:$repo_owner/$repo_name/$branch?dir=$flake_dir#$selected_hostname"

echo "Open a new terminal and run 'finish-setup' to finalize the setup"
