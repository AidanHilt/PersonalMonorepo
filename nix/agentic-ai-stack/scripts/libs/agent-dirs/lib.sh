#include personas

# The three fixed homes and the per-persona agent dirs.
#
# PI_USER_HOME is the `pi` user's actual home. It is assigned to the SANDBOXED
# process's HOME (never to nono itself -- see IMPLEMENTERS.md's "Sandbox HOME
# and the Go toolchain env"), because `sudo -u pi` does not reset $HOME the way
# a full login shell would.
# shellcheck disable=SC2034 # read by the scripts that source this library
PI_USER_HOME="/var/lib/pi"

# NIX_COMMAND_HOME is a THIRD home, for the mediated `nix` command only: it is
# the `HOME` work.base.json's command_policies.commands.nix sets, since a nono
# COMMAND sandbox inherits none of the session's grants.
# shellcheck disable=SC2034 # read by the scripts that source this library
NIX_COMMAND_HOME="/tmp/pi-nix-home"

# FIXED_PI_HOME holds the persistent per-persona PI_CODING_AGENT_DIR trees:
# FIXED_AGENT_DIR for work ($FIXED_PI_HOME/agent) and agent-<persona> for every
# other discovered one. Every session of a persona shares its persona's agent
# dir, whatever its --name, and no script ever deletes one (only
# adds/overwrites), which is what makes `pi --resume` work across launches. All
# of them sit under FIXED_PI_HOME so the single --add "$FIXED_PI_HOME" grant
# covers any, and they share the one web-search.json. The layout mirrors pi's
# own default ($HOME/.pi/agent) under $PI_USER_HOME, an inference from pi's own
# defaults. NOT overridable via env.
FIXED_PI_HOME="/var/lib/pi/.pi"
FIXED_AGENT_DIR="$FIXED_PI_HOME/agent"
# shellcheck disable=SC2034 # read by the scripts that source this library
FIXED_WEB_SEARCH_FILE="$FIXED_PI_HOME/web-search.json"

# agent_dir_for PERSONA: the single authority on per-persona agent dirs. `work`
# keeps the pre-hierarchy `agent/` directory rather than `agent-work/`; every
# other persona -- `dm` included -- lives at `agent-<persona>`. An unknown or
# undiscoverable persona is a hard error rather than a silent fall-back to work.
agent_dir_for() {
  local persona="${1:?agent_dir_for requires a persona name}"
  if [ "$persona" = "$DEFAULT_PERSONA" ]; then
    printf '%s\n' "$FIXED_AGENT_DIR"
    return 0
  fi
  persona_dir_for "$persona" >/dev/null || return 1
  printf '%s\n' "$FIXED_PI_HOME/agent-$persona"
}
