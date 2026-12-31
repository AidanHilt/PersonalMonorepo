#include stack-paths

# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONA_SHARED_NAME="shared"
# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONA_NAME_PATTERN="^[a-z][a-z0-9-]*$"
# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONA_PROFILE_BASENAME="profile.base.json"
# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONA_AGENT_SUBDIR="agent"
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
# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONA_LAUNCH_BASENAME="launch.json"
# shellcheck disable=SC2034 # read by the scripts that source this library
DEFAULT_PERSONA="work"

# shellcheck disable=SC2034 # read by the scripts that source this library
SHARED_PERSONA_DIR="$PERSONAS_DIR/$PERSONA_SHARED_NAME"
# shellcheck disable=SC2034 # read by the scripts that source this library
SHARED_AGENT_DIR="$SHARED_PERSONA_DIR/$PERSONA_AGENT_SUBDIR"
# shellcheck disable=SC2034 # read by the scripts that source this library
COMMON_PROFILE="$SHARED_PERSONA_DIR/common.base.json"
# shellcheck disable=SC2034 # read by the scripts that source this library
COMMON_PROFILE_NAME="pi-sandbox-common"
# shellcheck disable=SC2034 # read by the scripts that source this library
CONFIG_WEB_SEARCH="$SHARED_PERSONA_DIR/web-search.json"

# shellcheck disable=SC2329
persona_name_is_valid() {
  local name="${1:-}"
  [[ "$name" =~ $PERSONA_NAME_PATTERN ]]
}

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

# shellcheck disable=SC2329
persona_shared_agent_problem() {
  local agent="$SHARED_AGENT_DIR"
  if [ -L "$agent" ]; then
    printf '%s is a symlink\n' "$agent"
    return 0
  fi
  if [ -e "$agent" ] && [ ! -d "$agent" ]; then
    printf '%s is not a directory\n' "$agent"
  fi
}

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

# shellcheck disable=SC2329
persona_profile_for() {
  local dir
  dir="$(persona_dir_for "${1:?persona_profile_for requires a persona name}")" || return 1
  printf '%s/%s\n' "$dir" "$PERSONA_PROFILE_BASENAME"
}

# shellcheck disable=SC2329
persona_config_dir_for() {
  local dir
  dir="$(persona_dir_for "${1:?persona_config_dir_for requires a persona name}")" || return 1
  printf '%s/%s\n' "$dir" "$PERSONA_AGENT_SUBDIR"
}

# shellcheck disable=SC2329
persona_runtime_file_for() {
  local dir
  dir="$(persona_dir_for "${1:?persona_runtime_file_for requires a persona name}")" || return 1
  printf '%s/%s\n' "$dir" "$PERSONA_RUNTIME_BASENAME"
}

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

# shellcheck disable=SC2329
persona_git_identity_required() {
  [ "$(persona_runtime_field "${1:?persona_git_identity_required requires a persona name}" gitIdentity)" = "required" ]
}

# shellcheck disable=SC2329
persona_go_enabled() {
  [ "$(persona_runtime_field "${1:?persona_go_enabled requires a persona name}" go)" = "true" ]
}

# shellcheck disable=SC2329
persona_mediated_nix_enabled() {
  [ "$(persona_runtime_field "${1:?persona_mediated_nix_enabled requires a persona name}" mediatedNix)" = "true" ]
}

# shellcheck disable=SC2329
persona_auth_mode() {
  persona_runtime_field "${1:?persona_auth_mode requires a persona name}" auth
}

persona_launch_file_for() {
  local dir
  dir="$(persona_dir_for "${1:?persona_launch_file_for requires a persona name}")" || return 1
  printf '%s/%s\n' "$dir" "$PERSONA_LAUNCH_BASENAME"
}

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

# shellcheck disable=SC2329
persona_require_launchable() {
  local name="${1:?persona_require_launchable requires a persona name}" problem shared_problem
  persona_discover >/dev/null || return 1
  shared_problem="$(persona_shared_agent_problem)"
  if [ -n "$shared_problem" ]; then
    echo "error: the shared agent config tree is unusable: $shared_problem. It layers into every persona's agent dir ahead of that persona's own tree, so it must be a real directory or absent (see $PERSONAS_DIR/README.md)." >&2
    return 1
  fi
  persona_dir_for "$name" >/dev/null || return 1
  problem="$(persona_runtime_problem "$name")"
  if [ -n "$problem" ]; then
    echo "error: persona '$name' has an unusable runtime settings file $PERSONAS_DIR/$name/$PERSONA_RUNTIME_BASENAME: $problem. Fix it, or remove it to launch with the minimal defaults (gitIdentity $PERSONA_RUNTIME_GIT_IDENTITY_DEFAULT, go $PERSONA_RUNTIME_GO_DEFAULT, mediatedNix $PERSONA_RUNTIME_MEDIATED_NIX_DEFAULT, auth $PERSONA_RUNTIME_AUTH_DEFAULT) -- see $PERSONAS_DIR/README.md." >&2
    return 1
  fi
  return 0
}
