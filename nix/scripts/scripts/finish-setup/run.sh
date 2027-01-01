#!/bin/bash

#include printing-and-output
#include args-and-help
#include env-checks

set -euo pipefail

NO_REBOOT=false

args_description "Finish setting up a freshly installed Mac: agenix secrets, an rclone sync, wallpaper, login items, Firefox and a reboot."
args_example "$(basename "$0")"
args_example "$(basename "$0") --no-reboot"
args_flag "" "--no-reboot" NO_REBOOT "Leave the machine running instead of prompting for a reboot"

args_parse "$@" || {
  rc=$?
  exit "$(args_rc "$rc")"
}

require_monorepo

get_confirmation() {
  local prompt="$1"
  local response

  while true; do
    echo -n "$prompt (y/n): "
    read -r response
    case "$response" in
    [yY] | [yY][eE][sS]) return 0 ;;
    [nN] | [nN][oO]) return 1 ;;
    *) echo "Please enter y/n" ;;
    esac
  done
}

echo "📱 Let's finish setting up your Mac!"
sleep 1
mkdir -p "$HOME/Library/Application Support/Firefox"
touch "$HOME/Library/Application Support/Firefox/profiles.ini"

if get_confirmation "Agenix secrets are likely NOT decrypted at this point. Confirm to set them up"; then
  sudo ssh-keygen -A
  curl -F "file=@/etc/ssh/ssh_host_rsa_key.pub" https://x0.at
  echo "This is gonna suck, but you'll need to update the agenix secrets on a machine that's already set up."
  echo "The key that you need to download is at the link above. Make sure the rekeyed files are merged to master for continuing"
  read -p "Press any key to continue: " -n 1 -r
  echo
  git -C "$PERSONAL_MONOREPO_LOCATION" pull
  darwin-rebuild switch --flake "$PERSONAL_MONOREPO_LOCATION/nix/mono-flake"
fi

if get_confirmation "If you've enabled rsync for a personal machine, select yes to manually sync"; then
  mkdir -p "$HOME/KeePass" "$HOME/Wallpapers"
  rclone bisync drive:KeePass "$HOME/KeePass" --drive-skip-gdocs --resilient --create-empty-src-dirs --fix-case --slow-hash-sync-only --resync
  rclone bisync drive:Wallpapers "$HOME/Wallpapers" --drive-skip-gdocs --resilient --create-empty-src-dirs --fix-case --slow-hash-sync-only --resync
fi

if get_confirmation "Would you like to change your wallpaper?"; then
  echo "Opening Desktop & Screen Saver preferences..."
  open "x-apple.systempreferences:com.apple.preference.desktopscreeneffect" -W
fi

echo "⚙️ Enable the following apps in login items:"
echo "   • f.lux"
echo "   • Rectangle"
echo "   • Flycut"
echo "Opening Login Items preferences..."
open "x-apple.systempreferences:com.apple.LoginItems-Settings.extension" -W

echo "🦊 We're going to launch Firefox now. It's expected to fail - this is normal and will finalize some issues we have because of the nix+homebrew combo."
sleep 2
open -a "Firefox" || true
sleep 3

if [[ "$NO_REBOOT" == true ]]; then
  echo "✨ Setup complete! Reboot skipped, the machine keeps running."
elif get_confirmation "🔄 Would you like to reboot now?"; then
  echo "Rebooting in 5 seconds... Press Ctrl+C to cancel."
  sleep 5
  sudo reboot
else
  echo "✨ Setup complete! Please remember to reboot your computer soon."
fi
