#include stack-paths

# The personas hierarchy: one directory per persona, plus one reserved shared
# directory (see personas/README.md).
#
#   $PERSONAS_DIR/shared/common.base.json   the nono base every persona
#                                           profile extends BY NAME
#   $PERSONAS_DIR/shared/web-search.json    pi's web-search config, shared
#   $PERSONAS_DIR/<name>/profile.base.json  the persona's own nono profile
#   $PERSONAS_DIR/<name>/agent/             the persona's pi agent config tree
#   $PERSONAS_DIR/<name>/runtime.json       its launcher runtime settings
#                                           (optional -- absent means defaults)
#   $PERSONAS_DIR/<name>/launch.json        its launch settings (optional --
#                                           defaults, workdir and secrets; see
#                                           personas/README.md, consumed by the
#                                           launcher's persona-launch library)
#
# Nothing outside this library names a persona directory, its profile file, its
# agent directory or its runtime settings: discovery is a listing of
# $PERSONAS_DIR, and every path is derived from a validated persona name.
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
# Per-persona launcher runtime settings. Optional: an absent file means the
# documented minimal defaults below, which is what a new persona gets until it
# opts into more. Deliberately the SMALLEST possible surface -- every field
# changes what the launcher prepares for the payload and nothing here can grant
# a nono permission (those live in the persona's profile.base.json alone).
# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONA_RUNTIME_BASENAME="runtime.json"
# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONA_RUNTIME_GIT_IDENTITY_DEFAULT="optional"
# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONA_RUNTIME_GO_DEFAULT="false"
# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONA_RUNTIME_MEDIATED_NIX_DEFAULT="false"
# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONA_RUNTIME_AUTH_DEFAULT="shared"
# Per-persona launch settings (launch.json): the default launcher arguments,
# the optional default workdir and the persona's secret retrieval definitions.
# OPTIONAL -- absent means no defaults and no configured secrets; every
# retrieved value's NAME is still delivered only as a host environment
# variable. Read and applied by the launcher's persona-launch library, which
# validates the file through persona_launch_problem below -- the one copy of
# that schema.
# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONA_LAUNCH_BASENAME="launch.json"
# The persona a launch gets when --profile is not given.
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

# persona_runtime_file_for NAME: the persona's runtime settings file, whether or
# not it exists (absence means the documented defaults).
# shellcheck disable=SC2329
persona_runtime_file_for() {
  local dir
  dir="$(persona_dir_for "${1:?persona_runtime_file_for requires a persona name}")" || return 1
  printf '%s/%s\n' "$dir" "$PERSONA_RUNTIME_BASENAME"
}

# persona_runtime_problem NAME: prints a one-line reason why the persona's
# runtime settings file is unusable, or nothing when it is either absent (the
# defaults apply) or valid. Never exits.
#
# The file is a JSON object with any subset of the four documented fields, so
# every failure mode a typo can produce is refused here rather than resolving
# into a silent behaviour change: a symlink (never followed), a non-regular
# file, invalid JSON, a non-object, an unknown field, and a wrong type or
# out-of-range value for a known one.
# shellcheck disable=SC2329
persona_runtime_problem() {
  local name="${1:-}" file problem
  file="$PERSONAS_DIR/$name/$PERSONA_RUNTIME_BASENAME"
  if [ -L "$file" ]; then
    printf '%s is a symlink\n' "$file"
    return 0
  fi
  if [ ! -e "$file" ]; then
    return 0
  fi
  if [ ! -f "$file" ]; then
    printf '%s is not a regular file\n' "$file"
    return 0
  fi
  problem="$(jq -r '
    . as $doc
    | if ($doc | type) != "object" then
        "is not a JSON object"
      else
        (($doc | keys_unsorted) - ["gitIdentity", "go", "mediatedNix", "auth"]) as $unknown
        | if ($unknown | length) > 0 then
            "has unknown field(s): \($unknown | join(", "))"
          elif ($doc | has("gitIdentity"))
            and ((["required", "optional"] | index($doc.gitIdentity)) == null) then
            "gitIdentity must be \"required\" or \"optional\""
          elif ($doc | has("go")) and (($doc.go | type) != "boolean") then
            "go must be true or false"
          elif ($doc | has("mediatedNix")) and (($doc.mediatedNix | type) != "boolean") then
            "mediatedNix must be true or false"
          elif ($doc | has("auth"))
            and ((["shared", "local"] | index($doc.auth)) == null) then
            "auth must be \"shared\" or \"local\""
          else
            ""
          end
      end' "$file" 2>/dev/null)" || {
    printf 'is not valid JSON\n'
    return 0
  }
  [ -z "$problem" ] || printf '%s\n' "$problem"
}

# persona_runtime_field NAME FIELD: the persona's resolved setting for FIELD,
# falling back to its documented default. FIELD is one of gitIdentity, go,
# mediatedNix, auth.
# shellcheck disable=SC2329
persona_runtime_field() {
  local name="${1:?persona_runtime_field requires a persona name}"
  local field="${2:?persona_runtime_field requires a field name}"
  local default file value
  case "$field" in
  gitIdentity) default="$PERSONA_RUNTIME_GIT_IDENTITY_DEFAULT" ;;
  go) default="$PERSONA_RUNTIME_GO_DEFAULT" ;;
  mediatedNix) default="$PERSONA_RUNTIME_MEDIATED_NIX_DEFAULT" ;;
  auth) default="$PERSONA_RUNTIME_AUTH_DEFAULT" ;;
  *)
    echo "error: persona_runtime_field: unknown field '$field'" >&2
    return 1
    ;;
  esac
  file="$PERSONAS_DIR/$name/$PERSONA_RUNTIME_BASENAME"
  if [ ! -f "$file" ] || [ -L "$file" ]; then
    printf '%s\n' "$default"
    return 0
  fi
  value="$(jq -r --arg field "$field" 'if has($field) then .[$field] else empty end' "$file" 2>/dev/null)" || value=""
  if [ -z "$value" ]; then
    printf '%s\n' "$default"
  else
    printf '%s\n' "$value"
  fi
}

# persona_git_identity_required NAME: the persona's launch aborts when the
# workdir's effective git author identity cannot be resolved. Off (the default)
# means a missing identity only warns.
# shellcheck disable=SC2329
persona_git_identity_required() {
  [ "$(persona_runtime_field "${1:?persona_git_identity_required requires a persona name}" gitIdentity)" = "required" ]
}

# persona_go_enabled NAME: the launcher creates the Go cache/module directories
# and exports GOCACHE/GOPATH for this persona's sessions.
# shellcheck disable=SC2329
persona_go_enabled() {
  [ "$(persona_runtime_field "${1:?persona_go_enabled requires a persona name}" go)" = "true" ]
}

# persona_mediated_nix_enabled NAME: the launcher creates the mediated `nix`
# command's scratch HOME for this persona's sessions. The mediated policy itself
# is the persona profile's business; this only prepares the directory it needs.
# shellcheck disable=SC2329
persona_mediated_nix_enabled() {
  [ "$(persona_runtime_field "${1:?persona_mediated_nix_enabled requires a persona name}" mediatedNix)" = "true" ]
}

# persona_auth_mode NAME: "shared" points the persona's auth.json at the one
# shared OAuth store (only when the persona has none), "local" leaves the
# persona's own credentials untouched.
# shellcheck disable=SC2329
persona_auth_mode() {
  persona_runtime_field "${1:?persona_auth_mode requires a persona name}" auth
}

# persona_launch_file_for NAME: the persona's launch settings file (launch.json
# -- see personas/README.md), whether or not it exists (absence means no default
# flags, no default workdir and no configured secrets). Its one consumer is the
# launcher's persona-launch library.
persona_launch_file_for() {
  local dir
  dir="$(persona_dir_for "${1:?persona_launch_file_for requires a persona name}")" || return 1
  printf '%s/%s\n' "$dir" "$PERSONA_LAUNCH_BASENAME"
}

# persona_launch_problem NAME: prints a one-line reason why the persona's
# launch settings file is unusable, or nothing when it is either absent (the
# empty launch configuration applies) or valid. Never exits. Used by the
# persona-launch-config check to pin the shipped personas' launch settings, and
# by the launcher's persona-launch library before it applies them -- this jq
# program is the ONE copy of the schema, so the launcher and the check cannot
# drift apart.
#
# The file is a JSON object with any subset of three documented fields: flags
# (an array of strings), secrets (an array of objects, each a validated
# environment-variable name, a source of exactly "keepass" or "cat", and an
# explicit string argument list) and workdir (an object with a string "path"
# and an optional boolean "create"). Same refusal rules as runtime settings: a
# symlink is never followed, and invalid JSON, a non-object, an unknown field
# or a wrong type/value is reported rather than silently ignored. `secrets`
# and `workdir` are validated INDEPENDENTLY, so a file carrying both has to
# satisfy both rules -- neither may hide a defect in the other.
persona_launch_problem() {
  local name="${1:?persona_launch_problem requires a persona name}" file problem
  file="$PERSONAS_DIR/$name/$PERSONA_LAUNCH_BASENAME"
  if [ -L "$file" ]; then
    printf '%s is a symlink\n' "$file"
    return 0
  fi
  if [ ! -e "$file" ]; then
    return 0
  fi
  if [ ! -f "$file" ]; then
    printf '%s is not a regular file\n' "$file"
    return 0
  fi
  problem="$(jq -r '
    def secrets_problem:
      if type != "array" then
        "secrets must be an array"
      elif ([.[] | type] | any(. != "object")) then
        "secrets must be an array of objects"
      elif ((length - (map(.name) | unique | length)) > 0) then
        "duplicate secret name(s)"
      elif length == 0 then
        ""
      else
        ([.[]
          | if ((has("name") | not) or ((.name | type) != "string")) then
              "every secret needs a string \"name\""
            elif ((.name | test("^[A-Za-z_][A-Za-z0-9_]*$")) | not) then
              "secret name must be a valid environment variable name"
            elif ((has("source") | not) or ((.source | type) != "string")) then
              "every secret needs a string \"source\""
            elif ((.source != "keepass") and (.source != "cat")) then
              "secret source must be \"keepass\" or \"cat\""
            elif ((has("args") | not) or ((.args | type) != "array")) then
              "every secret needs an \"args\" array"
            elif ([.args[] | type] | any(. != "string")) then
              "secret args must be an array of strings"
            elif ((keys_unsorted - ["name", "source", "args"]) | length) > 0 then
              ("secret has unknown field(s): " + (keys_unsorted - ["name", "source", "args"] | join(", ")))
            else
              empty
            end]
          | (.[0] // ""))
      end;
    def workdir_problem:
      if type != "object" then
        "workdir must be an object"
      elif (((keys_unsorted) - ["path", "create"]) | length) > 0 then
        ("workdir has unknown field(s): " + ((keys_unsorted) - ["path", "create"] | join(", ")))
      elif ((has("path") | not) or ((.path | type) != "string")) then
        "workdir needs a string \"path\""
      elif (has("create") and ((.create | type) != "boolean")) then
        "workdir.create must be true or false"
      elif (.path | test("\\r|\\n")) then
        "workdir.path must not contain newlines"
      else
        ""
      end;
    . as $doc
    | if ($doc | type) != "object" then
        "is not a JSON object"
      else
        (($doc | keys_unsorted) - ["flags", "secrets", "workdir"]) as $unknown
        | if ($unknown | length) > 0 then
            "has unknown field(s): \($unknown | join(", "))"
          elif ($doc | has("flags")) and (($doc.flags | type) != "array") then
            "flags must be an array"
          elif ($doc | has("flags")) and ([$doc.flags[] | type] | any(. != "string")) then
            "flags must be an array of strings"
          elif ($doc | has("flags")) and ([$doc.flags[] | test("\\r|\\n")] | any) then
            "flags must not contain newlines"
          else
            [
              (if ($doc | has("secrets")) then ($doc.secrets | secrets_problem) else "" end),
              (if ($doc | has("workdir")) then ($doc.workdir | workdir_problem) else "" end)
            ]
            | map(select(length > 0))
            | (.[0] // "")
          end
      end' "$file" 2>/dev/null)" || {
    printf 'is not valid JSON\n'
    return 0
  }
  [ -z "$problem" ] || printf '%s\n' "$problem"
}

# persona_require_launchable NAME: NAME is discoverable AND its runtime settings
# are usable. Every valid persona launches through the same settings mechanism,
# so there is no allow-list here -- the settings alone decide what a launch
# prepares. Broken hierarchy entries and unusable settings are hard errors, and
# they are always raised before the launcher creates or modifies any state.
# shellcheck disable=SC2329
persona_require_launchable() {
  local name="${1:?persona_require_launchable requires a persona name}" problem
  # Enumerate the WHOLE hierarchy first: a persona directory that cannot be
  # used is a hard error for every launch, not just the broken one, so a
  # half-visible tree never gets silently narrowed to the entries that parse.
  persona_discover >/dev/null || return 1
  persona_dir_for "$name" >/dev/null || return 1
  problem="$(persona_runtime_problem "$name")"
  if [ -n "$problem" ]; then
    echo "error: persona '$name' has an unusable runtime settings file $PERSONAS_DIR/$name/$PERSONA_RUNTIME_BASENAME: $problem. Fix it, or remove it to launch with the minimal defaults (gitIdentity $PERSONA_RUNTIME_GIT_IDENTITY_DEFAULT, go $PERSONA_RUNTIME_GO_DEFAULT, mediatedNix $PERSONA_RUNTIME_MEDIATED_NIX_DEFAULT, auth $PERSONA_RUNTIME_AUTH_DEFAULT) -- see $PERSONAS_DIR/README.md." >&2
    return 1
  fi
  return 0
}
