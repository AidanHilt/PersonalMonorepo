#!/usr/bin/env zsh
set -e

# Install Nix
if [ ! -d /nix ]; then
  curl --proto '=https' --tlsv1.2 -sSf -L https://install.determinate.systems/nix | sh -s -- install
fi

if [ ! -d /opt/homebrew ]; then
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
fi

repo_owner="AidanHilt"
repo_name="PersonalMonorepo"
path="nix/mono-flake/machines/aarch64-darwin" # Optional path within the repository
branch="${1:-main}"                           # Default branch is main

hostnames_raw=$(/usr/bin/curl -s "https://api.github.com/repos/$repo_owner/$repo_name/contents/$path?ref=$branch" |
  /usr/bin/jq -r '.[] | select(.type=="dir") | .name')

hostnames=("${(f)$(echo "$hostnames_raw")}")

if [ ${#hostnames[@]} -eq 0 ] && [ $? -ne 0 ]; then
  echo "Error fetching repository contents" >&2
  return 1
fi

echo "Available hostnames:"
i=1
for hostname in "$hostnames[@]"; do
  echo "${i}) ${hostname}"
  i=$((i + 1))
done

# Get user selection with input validation
while true; do
  echo -n "\nSelect hostname (1-${#hostnames[@]}): "
  read selection
  index=$((selection - 1))

  # Check if input is a number and within valid range
  if [[ "$selection" =~ ^[0-9]+$ ]] && [ "$selection" -ge 1 ] && [ "$selection" -le ${#hostnames[@]} ]; then
    selected_hostname=${hostnames[@]:0:1}
    echo "\nYou selected: $selected_hostname"
    break
  else
    echo "Invalid selection. Please enter a number between 1 and ${#hostnames[@]}"
  fi
done

if [ -f /etc/auto_master ]; then
  /usr/bin/sudo /bin/mv /etc/auto_master /etc/auto_master.before-nix-darwin
fi

if [ ! -d ~/Library/Application\ Support/Firefox ]; then
  /bin/mkdir ~/Library/Application\ Support/Firefox
fi

if [ ! -f ~/Library/Application\ Support/Firefox/profiles.ini ]; then
  /usr/bin/touch ~/Library/Application\ Support/Firefox/profiles.ini
fi

#/usr/bin/sudo /nix/var/nix/profiles/default/bin/nix run nix-darwin#darwin-rebuild -- switch --flake "github:AidanHilt/PersonalMonorepo/project-appocalypse/knative-function-operator?dir=nix/mono-flake#$selected_hostname"
/usr/bin/sudo /nix/var/nix/profiles/default/bin/nix run nix-darwin#darwin-rebuild -- switch --flake "./mono-flake#hyperion"

echo "Open a new terminal and run 'finish-setup' to finalize the setup"
