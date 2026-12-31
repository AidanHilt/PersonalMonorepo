#!/usr/bin/env zsh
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

hostnames_raw=$(/usr/bin/curl -s "https://api.github.com/repos/$repo_owner/$repo_name/contents/$hosts_path?ref=$branch" |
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

while true; do
  echo -n "\nSelect hostname (1-${#hostnames[@]}): "
  read selection

  if [[ "$selection" =~ ^[0-9]+$ ]] && [ "$selection" -ge 1 ] && [ "$selection" -le ${#hostnames[@]} ]; then
    selected_hostname="${hostnames[selection]}"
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

/usr/bin/sudo /nix/var/nix/profiles/default/bin/nix run nix-darwin#darwin-rebuild -- switch --flake "github:$repo_owner/$repo_name/$branch?dir=$flake_dir#$selected_hostname"

echo "Open a new terminal and run 'finish-setup' to finalize the setup"
