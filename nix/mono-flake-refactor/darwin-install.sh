#!/usr/bin/env bash
set -e

curl_bin="${DARWIN_INSTALL_CURL:-/usr/bin/curl}"
jq_bin="${DARWIN_INSTALL_JQ:-/usr/bin/jq}"
git_bin="${DARWIN_INSTALL_GIT:-/usr/bin/git}"
sudo_bin="${DARWIN_INSTALL_SUDO:-/usr/bin/sudo}"
dry_run="${DARWIN_INSTALL_DRY_RUN:-0}"
utm_run_id="${DARWIN_INSTALL_UTM_RUN_ID:-}"

repo_owner="AidanHilt"
repo_name="PersonalMonorepo"
branch="${1:-main}"
flake_dir="${2:-nix/mono-flake}"
hosts_path="$flake_dir/machines/aarch64-darwin"

utm_flake_dir="nix/mono-flake-refactor"
utm_checkout_dir="$HOME/PersonalMonorepo"
utm_finish="/run/current-system/sw/bin/utm-test-finish"

is_valid_ref() {
  case "$1" in
  '' | -* | . | .. | /* | */ | *..* | *[!A-Za-z0-9._/-]*) return 1 ;;
  esac
}

is_valid_run_id() {
  case "$1" in
  '' | -* | . | .. | *..* | *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  [ "${#1}" -le 64 ]
}

# Prints "absent", "reuse", or "conflict:<reason>" for the test checkout.
utm_checkout_state() {
  local current_branch

  if [ ! -e "$utm_checkout_dir" ]; then
    echo absent
  elif [ ! -d "$utm_checkout_dir/.git" ]; then
    echo "conflict:not a git checkout"
  else
    current_branch=$("$git_bin" -C "$utm_checkout_dir" rev-parse --abbrev-ref HEAD 2>/dev/null) || current_branch=""
    if [ "$current_branch" = "$branch" ]; then
      echo reuse
    else
      echo "conflict:on branch '${current_branch:-unknown}'"
    fi
  fi
}

if ! is_valid_ref "$flake_dir"; then
  echo "Error: invalid flake directory '$flake_dir'" >&2
  exit 1
fi

if ! is_valid_ref "$branch"; then
  echo "Error: invalid branch '$branch'" >&2
  exit 1
fi

utm_checkout_state_seen=""
if [ -n "$utm_run_id" ]; then
  if ! is_valid_run_id "$utm_run_id"; then
    echo "Error: invalid UTM run id '$utm_run_id'" >&2
    exit 1
  fi

  if [ "$flake_dir" != "$utm_flake_dir" ]; then
    echo "Error: a UTM test run requires the $utm_flake_dir flake directory" >&2
    exit 1
  fi

  utm_checkout_state_seen="$(utm_checkout_state)"
  case "$utm_checkout_state_seen" in
  conflict:*)
    echo "Error: cannot reuse $utm_checkout_dir for a run of branch '$branch': ${utm_checkout_state_seen#conflict:}" >&2
    exit 1
    ;;
  esac
fi

if [ "$dry_run" != "1" ]; then
  if [ ! -d /nix ]; then
    "$curl_bin" --proto '=https' --tlsv1.2 -sSf -L https://nixos.org/nix/install | sh -s -- --daemon
  fi

  if [ ! -d /opt/homebrew ]; then
    /bin/bash -c "$("$curl_bin" -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  fi
fi

hostnames_raw=$("$curl_bin" -fsS "https://api.github.com/repos/$repo_owner/$repo_name/contents/$hosts_path?ref=$branch" |
  "$jq_bin" -r 'if type != "array" then error("unexpected GitHub API response") else .[] | select(.type=="dir") | .name end') || {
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

flake_ref="github:$repo_owner/$repo_name/$branch?dir=$flake_dir#$selected_hostname"

nix_command=(
  /nix/var/nix/profiles/default/bin/nix
  --extra-experimental-features "nix-command flakes"
  run nix-darwin#darwin-rebuild
  --
  switch --flake "$flake_ref"
)

if [ "$dry_run" = "1" ]; then
  printf 'flake dir: %s\nbranch: %s\nhost: %s\nreference: %s\n' "$flake_dir" "$branch" "$selected_hostname" "$flake_ref"
  printf 'rebuild: %s\n' "${nix_command[*]}"
  if [ -n "$utm_run_id" ]; then
    printf 'utm run: %s\nutm checkout: %s %s\nutm finish: %s %s\n' \
      "$utm_run_id" "$utm_checkout_dir" "$utm_checkout_state_seen" "$utm_finish" "$utm_run_id"
  fi
  exit 0
fi

if [ -f /etc/auto_master ]; then
  "$sudo_bin" /bin/mv /etc/auto_master /etc/auto_master.before-nix-darwin
fi

if [ ! -d "$HOME/Library/Application Support/Firefox" ]; then
  /bin/mkdir "$HOME/Library/Application Support/Firefox"
fi

if [ ! -f "$HOME/Library/Application Support/Firefox/profiles.ini" ]; then
  /usr/bin/touch "$HOME/Library/Application Support/Firefox/profiles.ini"
fi

"$sudo_bin" "${nix_command[@]}"

if [ -n "$utm_run_id" ]; then
  if [ ! -x "$utm_finish" ]; then
    echo "Error: $utm_finish is missing; the activated $flake_dir configuration does not install the test wrapper" >&2
    exit 1
  fi

  utm_state="$(utm_checkout_state)"
  case "$utm_state" in
  absent)
    "$git_bin" clone --branch "$branch" --depth 1 "https://github.com/$repo_owner/$repo_name.git" "$utm_checkout_dir"
    ;;
  reuse)
    echo "Reusing the existing checkout at $utm_checkout_dir"
    ;;
  *)
    echo "Error: cannot reuse $utm_checkout_dir for a run of branch '$branch': $utm_state" >&2
    exit 1
    ;;
  esac

  echo "Starting the interactive finish setup for run $utm_run_id in this terminal"
  PATH="/run/current-system/sw/bin:$HOME/.nix-profile/bin:$PATH"
  export PATH
  exec "$utm_finish" "$utm_run_id"
fi

echo "Open a new terminal and run 'finish-setup' to finalize the setup"
