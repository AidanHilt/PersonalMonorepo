# The selected stack instance, and the source tree every stack script reads.
#
# persona profiles and agent config trees (personas/) are read straight from the
# stack's own source tree (as the invoking user) rather than re-packaged into the
# store the way these scripts themselves are; a persona's config tree is streamed
# in through a tar pipe (pi-writes' write_as_pi/tar_copy_to_pi), so it need not be
# `pi`-readable in place.

# Provided by the environment of every caller (flake.nix's app wrappers set the
# store paths; a standalone run has to set it), checked once here so a missing
# value fails at the first read rather than at an unrelated later command.
PERSONAL_MONOREPO_LOCATION="${PERSONAL_MONOREPO_LOCATION:?PERSONAL_MONOREPO_LOCATION must point at the monorepo checkout}"
# The stack INSTANCE these scripts were built from, as flake.nix's app wrapper
# exports it: this flake's own source tree -- a read-only store copy for a flake
# reference. lib-common.sh derives it from its own location for a standalone
# harness. Nothing here names a directory in the repository, so the stack runs
# under any stack-directory name.
PI_STACK_INSTANCE="${PI_STACK_INSTANCE:?PI_STACK_INSTANCE must point at the selected stack instance}"
# The source tree every runtime resource resolves from: personas/, gen-profile.sh,
# lib-common.sh (the --detached wrapper's own copy), and the flake references
# stack_flake_ref derives for the extension/skill bundle builds. That tree IS the
# selected instance -- immutable, so it is the same tree the apps were built from
# no matter which directory produced it -- and never a checkout looked up in the
# repository by name or by content.
# shellcheck disable=SC2034 # read by the scripts that source this library
STACK_DIR="$PI_STACK_INSTANCE"
# The --detached wrapper sources lib-common.sh in its own process, so it has to
# reach the same instance rather than re-deriving another one.
export PI_STACK_INSTANCE
# One directory per persona plus the reserved shared directory; the ONE root
# the personas library derives every persona path from (personas/README.md).
# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONAS_DIR="$STACK_DIR/personas"

# TRANSIENT per-session bookkeeping only (see IMPLEMENTERS.md's "Per-session
# state layout"): a live nono session is independently discoverable via `nono
# ps`, never by this directory existing. Overridable so tests can redirect it.
# shellcheck disable=SC2034 # read by the scripts that source this library
SESSIONS_ROOT="${PI_STACK_SESSIONS_ROOT:-/tmp/pi-sessions}"

# stack_flake_ref: the flake reference every runtime bundle build goes through.
# The `path:` scheme is REQUIRED, not decoration: a schemeless filesystem path
# inside a Git work tree is resolved THROUGH that repository, and a store copy of
# this monorepo is exactly that, so `<instance>#<attr>` evaluates against the
# source tree and answers with it instead of the flake's package output. `path:`
# states that this directory IS the flake, so the attribute comes from it.
# shellcheck disable=SC2329 # invoked by the launcher and by the checks
stack_flake_ref() {
  printf 'path:%s\n' "$STACK_DIR"
}
