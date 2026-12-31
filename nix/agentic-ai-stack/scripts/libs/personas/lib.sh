#include stack-paths

#include stack-paths

# The personas hierarchy: one directory per persona, plus one reserved shared
# directory (see personas/README.md).
#
#   $PERSONAS_DIR/shared/common.base.json   the nono base every persona
#                                           profile extends BY NAME
#   $PERSONAS_DIR/shared/web-search.json    pi's web-search config, shared
#   $PERSONAS_DIR/<name>/profile.base.json  the persona's own nono profile
#   $PERSONAS_DIR/<name>/agent/             the persona's pi agent config tree
#
# Nothing outside this library names a persona directory, its profile file or
# its agent directory: discovery is a listing of $PERSONAS_DIR, and every path
# is derived from a validated persona name.
#
# Discovery is a plain directory read, so the safety rules are about what it
# REFUSES. A persona name has to match PERSONA_NAME_PATTERN -- lowercase
# alphanumerics and hyphens, starting with a letter -- which excludes "..", a
# leading "-", a "/" and a "." prefix outright, so a derived path can never
# leave $PERSONAS_DIR. The persona directory, its profile file and its agent
# directory must each be a real file/directory rather than a symlink, so a link
# pointing outside the checkout is refused instead of followed. The only
# entries that are skipped are the ones that cannot be a persona at all (a
# top-level FILE such as this directory's README.md, and a ".*" directory);
# every other candidate that fails those rules is a hard error, because a
# hierarchy that cannot be enumerated is never silently narrowed.

# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONA_SHARED_NAME="shared"
# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONA_NAME_PATTERN="^[a-z][a-z0-9-]*$"
# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONA_PROFILE_BASENAME="profile.base.json"
# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONA_AGENT_SUBDIR="agent"
# The personas whose RUNTIME behaviour is defined, and so the only ones that
# can launch; discovery may well return more (see persona_require_supported).
# shellcheck disable=SC2034 # read by the scripts that source this library
SUPPORTED_PERSONAS="work dm"
# shellcheck disable=SC2034 # read by the scripts that source this library
DEFAULT_PERSONA="work"

# The reserved shared directory, the one nono base persona profiles name in
# their `extends`, and the web-search config every persona gets. nono resolves
# an `extends` entry relative to the extending profile's own directory, which is
# why the launcher copies COMMON_PROFILE beside each generated launch profile
# under COMMON_PROFILE_NAME.
# shellcheck disable=SC2034 # read by the scripts that source this library
SHARED_PERSONA_DIR="$PERSONAS_DIR/$PERSONA_SHARED_NAME"
# shellcheck disable=SC2034 # read by the scripts that source this library
COMMON_PROFILE="$SHARED_PERSONA_DIR/common.base.json"
# shellcheck disable=SC2034 # read by the scripts that source this library
COMMON_PROFILE_NAME="pi-sandbox-common"
# shellcheck disable=SC2034 # read by the scripts that source this library
CONFIG_WEB_SEARCH="$SHARED_PERSONA_DIR/web-search.json"

# persona_name_is_valid NAME: NAME is usable as a persona directory name.
# shellcheck disable=SC2329
persona_name_is_valid() {
  local name="${1:-}"
  [[ "$name" =~ $PERSONA_NAME_PATTERN ]]
}

# persona_problem NAME: prints a one-line reason why $PERSONAS_DIR/NAME is not
# a usable persona directory, or nothing at all when it is one. Never exits, so
# callers can both test and report the same reason.
# shellcheck disable=SC2329
persona_problem() {
  local name="${1:-}"
  if ! persona_name_is_valid "$name"; then
    printf 'its name does not match %s\n' "$PERSONA_NAME_PATTERN"
    return 0
  fi
  if [ "$name" = "$PERSONA_SHARED_NAME" ]; then
    printf '%s is the reserved shared directory, not a persona\n' "$PERSONA_SHARED_NAME"
    return 0
  fi
  local dir="$PERSONAS_DIR/$name"
  local profile="$dir/$PERSONA_PROFILE_BASENAME"
  local agent="$dir/$PERSONA_AGENT_SUBDIR"
  if [ -L "$dir" ] || [ ! -d "$dir" ]; then
    printf '%s is not a real directory\n' "$dir"
  elif [ -L "$profile" ] || [ ! -f "$profile" ]; then
    printf '%s is missing, not a regular file, or a symlink\n' "$profile"
  elif [ -L "$agent" ] || [ ! -d "$agent" ]; then
    printf '%s is missing, not a directory, or a symlink\n' "$agent"
  fi
}

# persona_dirs_present: prints every entry name under $PERSONAS_DIR that is a
# persona candidate -- a directory (or a symlink to one, so a symlinked persona
# directory is reported rather than skipped), minus the reserved shared
# directory and minus ".*" scratch directories. A top-level regular file (this
# directory's own README.md) is not a persona and is skipped.
# shellcheck disable=SC2329
persona_dirs_present() {
  local entry name
  if [ ! -d "$PERSONAS_DIR" ]; then
    echo "error: no personas directory at $PERSONAS_DIR" >&2
    return 1
  fi
  for entry in "$PERSONAS_DIR"/*; do
    if [ ! -d "$entry" ] && [ ! -L "$entry" ]; then
      continue
    fi
    name="${entry##*/}"
    case "$name" in
    "$PERSONA_SHARED_NAME" | .*) continue ;;
    esac
    printf '%s\n' "$name"
  done
}

# persona_discover: every usable persona name under $PERSONAS_DIR, one per
# line. A candidate that fails persona_problem is a hard error: enumerating a
# hierarchy of unknown completeness would let a broken persona disappear
# silently.
# shellcheck disable=SC2329
persona_discover() {
  local name problem
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    problem="$(persona_problem "$name")"
    if [ -n "$problem" ]; then
      echo "error: $PERSONAS_DIR/$name is not a usable persona directory: $problem. A persona directory holds $PERSONA_PROFILE_BASENAME and $PERSONA_AGENT_SUBDIR/ (see $PERSONAS_DIR/README.md)." >&2
      return 1
    fi
    printf '%s\n' "$name"
  done < <(persona_dirs_present)
}

# persona_dir_for NAME: the persona's directory, or a hard error naming every
# persona that IS discoverable.
# shellcheck disable=SC2329
persona_dir_for() {
  local name="${1:?persona_dir_for requires a persona name}" problem discovered
  problem="$(persona_problem "$name")"
  if [ -z "$problem" ]; then
    printf '%s\n' "$PERSONAS_DIR/$name"
    return 0
  fi
  discovered="$(persona_discover)" || return 1
  discovered="$(printf '%s' "$discovered" | awk 'NF {printf "%s ", $0}')"
  echo "error: '$name' is not a persona directory: $problem. Discovered personas: ${discovered:-<none>}." >&2
  return 1
}

# persona_profile_for NAME: the persona's own nono profile.
# shellcheck disable=SC2329
persona_profile_for() {
  local dir
  dir="$(persona_dir_for "${1:?persona_profile_for requires a persona name}")" || return 1
  printf '%s/%s\n' "$dir" "$PERSONA_PROFILE_BASENAME"
}

# persona_config_dir_for NAME: the persona's pi agent config tree, the source
# the launcher streams into that persona's agent dir on every launch.
# shellcheck disable=SC2329
persona_config_dir_for() {
  local dir
  dir="$(persona_dir_for "${1:?persona_config_dir_for requires a persona name}")" || return 1
  printf '%s/%s\n' "$dir" "$PERSONA_AGENT_SUBDIR"
}

# persona_supported NAME: NAME's RUNTIME behaviour is defined, so it can
# launch. Every other discovered persona is recognised but refused: no persona
# is ever inferred to behave like work or dm.
# shellcheck disable=SC2329
persona_supported() {
  case " ${SUPPORTED_PERSONAS} " in
  *" ${1:-} "*) return 0 ;;
  esac
  return 1
}

# persona_require_supported NAME: NAME is both discoverable and launchable. The
# failure modes (unknown, reserved, discovered-but-unsupported) each get their
# own message, because they call for different fixes.
# shellcheck disable=SC2329
persona_require_supported() {
  local name="${1:?persona_require_supported requires a persona name}"
  # Enumerate the WHOLE hierarchy first: a persona directory that cannot be
  # used is a hard error for every launch, not just the broken one, so a
  # half-visible tree never gets silently narrowed to the entries that parse.
  persona_discover >/dev/null || return 1
  if ! persona_dir_for "$name" >/dev/null; then
    return 1
  fi
  if persona_supported "$name"; then
    return 0
  fi
  echo "error: persona '$name' was discovered at $PERSONAS_DIR/$name but cannot be launched yet: only the personas whose runtime behaviour is defined ($SUPPORTED_PERSONAS) launch, and '$name' is not one of them. Running it as 'work' or 'dm' would silently grant the wrong reach (agent dir, credentials, toolchain environment, launcher wrapper), so this launcher refuses it. Define those pieces in a separate change first -- see $PERSONAS_DIR/README.md." >&2
  return 1
}
