# The three fixed homes and the per-profile agent dirs.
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

# FIXED_PI_HOME holds the persistent per-profile PI_CODING_AGENT_DIR trees:
# FIXED_AGENT_DIR for work ($FIXED_PI_HOME/agent) and agent-dm for DM. Every
# session of a profile shares its profile's agent dir, whatever its --name, and
# no script ever deletes either (only adds/overwrites), which is what makes
# `pi --resume` work across launches. Both sit under FIXED_PI_HOME so the single
# --add "$FIXED_PI_HOME" grant covers either, and they share the one
# web-search.json. The layout mirrors pi's own default ($HOME/.pi/agent) under
# $PI_USER_HOME, an inference from pi's own defaults. NOT overridable via env.
FIXED_PI_HOME="/var/lib/pi/.pi"
FIXED_AGENT_DIR="$FIXED_PI_HOME/agent"
# shellcheck disable=SC2034 # read by the scripts that source this library
FIXED_WEB_SEARCH_FILE="$FIXED_PI_HOME/web-search.json"

# agent_dir_for PROFILE: the single authority on per-profile agent dirs. An
# unknown profile is a hard error rather than a silent fall-back to work.
agent_dir_for() {
  local profile="${1:?agent_dir_for requires a PROFILE}"
  case "$profile" in
  work) printf '%s\n' "$FIXED_AGENT_DIR" ;;
  dm) printf '%s\n' "$FIXED_PI_HOME/agent-dm" ;;
  *)
    echo "error: unknown profile '$profile' (expected 'work' or 'dm')" >&2
    return 1
    ;;
  esac
}
