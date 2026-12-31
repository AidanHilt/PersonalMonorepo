#include personas

# shellcheck disable=SC2034 # read by the scripts that source this library
PI_USER_HOME="/var/lib/pi"

# shellcheck disable=SC2034 # read by the scripts that source this library
NIX_COMMAND_HOME="/tmp/pi-nix-home"

FIXED_PI_HOME="/var/lib/pi/.pi"
# shellcheck disable=SC2034 # read by the scripts that source this library
FIXED_WEB_SEARCH_FILE="$FIXED_PI_HOME/web-search.json"

agent_dir_for() {
  local persona="${1:?agent_dir_for requires a persona name}"
  persona_dir_for "$persona" >/dev/null || return 1
  printf '%s\n' "$FIXED_PI_HOME/agent-$persona"
}
