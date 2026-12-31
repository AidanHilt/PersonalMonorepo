# Repository-relative roots every stack script shares.
#
# persona profiles and agent config trees (personas/) are read straight from the
# checkout (as the invoking user) rather than re-packaged into the store the way
# these scripts themselves are; a persona's config tree is streamed in through a
# tar pipe (pi-writes' write_as_pi/tar_copy_to_pi), so it need not be `pi`-
# readable in place.

# Provided by the environment of every caller (flake.nix's app wrappers set the
# store paths; a standalone run has to set it), checked once here so a missing
# value fails at the first read rather than at an unrelated later command.
PERSONAL_MONOREPO_LOCATION="${PERSONAL_MONOREPO_LOCATION:?PERSONAL_MONOREPO_LOCATION must point at the monorepo checkout}"
# shellcheck disable=SC2034 # read by the scripts that source this library
STACK_DIR="$PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack"
# One directory per persona plus the reserved shared directory; the ONE root
# the personas library derives every persona path from (personas/README.md).
# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONAS_DIR="$STACK_DIR/personas"

# TRANSIENT per-session bookkeeping only (see IMPLEMENTERS.md's "Per-session
# state layout"): a live nono session is independently discoverable via `nono
# ps`, never by this directory existing. Overridable so tests can redirect it.
SESSIONS_ROOT="${PI_STACK_SESSIONS_ROOT:-/tmp/pi-sessions}"
