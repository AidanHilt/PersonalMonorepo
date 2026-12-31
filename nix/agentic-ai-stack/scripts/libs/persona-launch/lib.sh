#include personas

# A persona's launch settings (personas/<name>/launch.json -- schema and
# semantics in personas/README.md): the launcher arguments this launch starts
# from, an optional default workdir, and the persona's secret retrieval
# definitions.
#
# The launcher applies them in TWO steps, because its own argument loop knows
# what the caller asked for only once it has parsed:
#
#   launch_settings_argv NAME   BEFORE parsing -- validates the file and builds
#                               the persona's default arguments in
#                               LAUNCH_SETTINGS_ARGS, which the launcher parses
#                               ahead of the caller's (`parse_args
#                               "${LAUNCH_SETTINGS_ARGS[@]}" "$@"`), so a caller
#                               flag always wins. The configured workdir is
#                               validated here but neither created nor resolved.
#   launch_workdir_default      AFTER parsing -- creates the configured default
#   launch_secrets_retrieve     workdir when the caller gave no --workdir and
#                               the configuration asks for creation, and
#                               retrieves every configured secret the caller
#                               did not supply, as PI_SANDBOX__SECRET__<NAME>.
#
# The schema itself is the personas library's persona_launch_problem, the one
# copy of it: a file that fails it is refused before anything is retrieved or
# created. Configuration is data, never code -- values are argv tokens,
# string-replaced for exactly two placeholders and never eval'd, and only three
# executables can ever run: jq (to read the file), coreutils' cat and the
# keepass retrieval helper, all resolved by the launcher to Nix store paths.

# The environment prefix a retrieved value travels under: the launcher's own
# --secret namespace scan converts it to the bare NAME inside the session, so a
# value never reaches an argument, a log line or a configuration file.
# shellcheck disable=SC2034 # read by the launcher that includes this library
LAUNCH_SECRET_ENV_PREFIX="PI_SANDBOX__SECRET__"
# Where a retrieval's captured helper stderr is kept: created mode 0600 by
# mktemp and never swept. A fixed literal, never read from the environment, so
# a launch always writes the same private files at the one path a user can look
# in. Their contents may be sensitive, so they are never printed or read back;
# only a failure names the file.
# shellcheck disable=SC2034 # read by the launcher that includes this library
readonly LAUNCH_SECRET_STDERR_DIR="/tmp"
# Every launcher flag a launch configuration may supply. --profile and
# --workdir are deliberately absent: the profile decides WHICH persona's
# configuration supplied these defaults, and a workdir belongs in the workdir
# section.
# shellcheck disable=SC2034 # read by the launcher that includes this library
LAUNCH_SETTINGS_ALLOWED_FLAGS="--add, --clone, --secret, --name, --audit, --voice, --detached, --resume, --dry-run"

# The three binaries this library runs are resolved by the launcher before it
# calls in (flake.nix's start-agent prelude pins jq, coreutils' cat and the
# keepass retrieval helper to store paths); these defaults keep a standalone
# run working.
: "${JQ_BIN:=jq}"
: "${CAT_BIN:=cat}"
: "${KEEPASS_RETRIEVE_BIN:=keepass-retrieve-secret}"

# launch_config_value FILE EXPR WHERE: prints one string field of FILE, at jq
# EXPR, refusing an embedded newline -- jq -r output is line-based, so a
# newline inside a configured token would silently split it. WHERE names the
# field in the refusal.
# shellcheck disable=SC2329
launch_config_value() {
  local file="$1" expr="$2" where="$3" value
  if [ "$("$JQ_BIN" -j "$expr | test(\"\\\\r|\\\\n\")" "$file")" = "true" ]; then
    echo "error: $where contains a newline, which a launch setting cannot carry" >&2
    return 1
  fi
  if ! value="$("$JQ_BIN" -r "$expr" "$file")"; then
    echo "error: could not read $where from $file" >&2
    return 1
  fi
  printf '%s\n' "$value"
}

# launch_config_count FILE EXPR: the array length EXPR (a jq program such as
# '.flags | length') evaluates to. An absent array is 0 -- jq's length of null --
# and anything that is not a number is refused rather than used as a count.
# shellcheck disable=SC2329
launch_config_count() {
  local file="$1" expr="$2" count
  if ! count="$("$JQ_BIN" -r "$expr" "$file")"; then
    echo "error: could not read '$expr' from $file" >&2
    return 1
  fi
  if [[ ! "$count" =~ ^[0-9]+$ ]]; then
    echo "error: $file: '$expr' is not an array" >&2
    return 1
  fi
  printf '%s\n' "$count"
}

# launch_config_expand VALUE WHERE: substitutes exactly ${HOME} and
# ${PERSONAL_MONOREPO_LOCATION} in a configured value and refuses any other
# placeholder-shaped text. Configuration is never shell-evaluated.
# shellcheck disable=SC2016,SC2329 # the ${...} tokens below are literal
# patterns -- substituting placeholder text in configured values, never
# expansions of this shell's own variables at pattern position.
launch_config_expand() {
  local value="$1" where="$2" expanded
  if [[ "$value" != *'${'* ]]; then
    printf '%s\n' "$value"
    return 0
  fi
  expanded="${value//'${HOME}'/$HOME}"
  expanded="${expanded//'${PERSONAL_MONOREPO_LOCATION}'/$PERSONAL_MONOREPO_LOCATION}"
  if [[ "$expanded" == *'${'* ]]; then
    echo "error: $where uses an unsupported placeholder: $value (only \${HOME} and \${PERSONAL_MONOREPO_LOCATION} are expanded)" >&2
    return 1
  fi
  printf '%s\n' "$expanded"
}

# launch_caller_secret_requested NAME: whether the caller passed --secret for
# NAME. An explicit caller value wins per NAME: the persona's configured
# retrieval for that NAME is skipped entirely.
# shellcheck disable=SC2329
launch_caller_secret_requested() {
  local name="$1" arg
  for arg in "${SECRET_ARGS[@]:-}"; do
    [ -n "$arg" ] || continue
    if [ "${arg%%=*}" = "$name" ]; then
      return 0
    fi
  done
  return 1
}

# launch_settings_argv NAME: validates the persona's launch settings and builds
# its default launcher arguments, in argv order, in LAUNCH_SETTINGS_ARGS. Sets
# LAUNCH_SETTINGS_FILE, LAUNCH_SETTINGS_SECRETS, LAUNCH_WORKDIR_PATH and
# LAUNCH_WORKDIR_CREATE. An absent file means no defaults at all, which is
# valid; a file that fails persona_launch_problem is refused here, before
# anything is retrieved or created.
# shellcheck disable=SC2329
launch_settings_argv() {
  local name="${1:?launch_settings_argv requires a persona name}"
  local problem file count i next flag value create segment
  local -a segments=()
  LAUNCH_SETTINGS_FILE=""
  LAUNCH_SETTINGS_ARGS=()
  LAUNCH_SETTINGS_SECRETS=""
  LAUNCH_RETRIEVED_SECRETS=""
  LAUNCH_WORKDIR_PATH=""
  LAUNCH_WORKDIR_CREATE=0
  LAUNCH_WORKDIR_FROM_SETTINGS=0
  file="$(persona_launch_file_for "$name")" || return 1
  LAUNCH_SETTINGS_FILE="$file"
  [ -e "$file" ] || return 0
  problem="$(persona_launch_problem "$name")"
  if [ -n "$problem" ]; then
    echo "error: persona '$name' has an unusable launch settings file $file: $problem. Fix it, or remove it to launch with no defaults (see $PERSONAS_DIR/README.md)." >&2
    return 1
  fi

  count="$(launch_config_count "$file" '.flags | length')" || return 1
  i=0
  while [ "$i" -lt "$count" ]; do
    flag="$(launch_config_value "$file" ".flags[$i]" "$file flags[$i]")" || return 1
    case "$flag" in
    --profile)
      echo "error: $file flags may not contain '--profile' -- the profile selects which persona's launch settings supply the defaults; pass it on the command line" >&2
      return 1
      ;;
    --workdir)
      echo "error: $file flags may not contain '--workdir' -- use the file's workdir section instead" >&2
      return 1
      ;;
    --help | -h)
      echo "error: $file flags may not contain '$flag'" >&2
      return 1
      ;;
    --name | --secret | --add | --clone)
      next=$((i + 1))
      if [ "$next" -ge "$count" ]; then
        echo "error: $file flags: '$flag' needs a value" >&2
        return 1
      fi
      value="$(launch_config_value "$file" ".flags[$next]" "$file flags[$next]")" || return 1
      value="$(launch_config_expand "$value" "$file flags[$next]")" || return 1
      LAUNCH_SETTINGS_ARGS+=("$flag" "$value")
      i=$next
      ;;
    --name=* | --secret=* | --add=* | --clone=*)
      value="$(launch_config_expand "$flag" "$file flags[$i]")" || return 1
      LAUNCH_SETTINGS_ARGS+=("$value")
      ;;
    --audit | --voice | --detached | --resume | --dry-run)
      LAUNCH_SETTINGS_ARGS+=("$flag")
      ;;
    *)
      echo "error: $file flags may not use '$flag' (allowed: $LAUNCH_SETTINGS_ALLOWED_FLAGS)" >&2
      return 1
      ;;
    esac
    i=$((i + 1))
  done

  count="$(launch_config_count "$file" '.secrets | length')" || return 1
  i=0
  while [ "$i" -lt "$count" ]; do
    value="$(launch_config_value "$file" ".secrets[$i].name" "$file secrets[$i].name")" || return 1
    next="$(launch_config_value "$file" ".secrets[$i].source" "$file secrets[$i].source")" || return 1
    LAUNCH_SETTINGS_SECRETS="$LAUNCH_SETTINGS_SECRETS ${value}:${next}"
    i=$((i + 1))
  done
  LAUNCH_SETTINGS_SECRETS="${LAUNCH_SETTINGS_SECRETS# }"

  if [ "$("$JQ_BIN" -r 'has("workdir")' "$file")" = "true" ]; then
    value="$(launch_config_value "$file" '.workdir.path' "$file workdir.path")" || return 1
    value="$(launch_config_expand "$value" "$file workdir.path")" || return 1
    case "$value" in
    /*) ;;
    *)
      echo "error: $file workdir.path must be an absolute path (got: '$value')" >&2
      return 1
      ;;
    esac
    IFS='/' read -r -a segments <<<"$value"
    for segment in "${segments[@]}"; do
      if [ "$segment" = ".." ]; then
        echo "error: $file workdir.path must not contain '..' path segments (got: '$value')" >&2
        return 1
      fi
    done
    LAUNCH_WORKDIR_PATH="$value"
    create="$("$JQ_BIN" -r '.workdir.create // false' "$file")" || return 1
    if [ "$create" = "true" ]; then
      LAUNCH_WORKDIR_CREATE=1
    fi
  fi
  return 0
}

# launch_workdir_default: points WORKDIR_FLAG at the configured default when the
# caller gave no --workdir, creating the directory only when the configuration
# asks for it. A caller-provided --workdir is never created -- the launcher's
# own share_path_check requires it to exist and applies to it unchanged.
# shellcheck disable=SC2329
launch_workdir_default() {
  local resolved
  if [ -n "$WORKDIR_FLAG" ] || [ -z "$LAUNCH_WORKDIR_PATH" ]; then
    return 0
  fi
  if [ "$LAUNCH_WORKDIR_CREATE" = "1" ]; then
    mkdir -p "$LAUNCH_WORKDIR_PATH"
  fi
  if [ ! -d "$LAUNCH_WORKDIR_PATH" ]; then
    echo "error: the configured workdir $LAUNCH_WORKDIR_PATH does not exist, and its launch settings do not create it (workdir.create)" >&2
    return 1
  fi
  resolved="$(cd "$LAUNCH_WORKDIR_PATH" && pwd -P)"
  WORKDIR_FLAG="$resolved"
  LAUNCH_WORKDIR_FROM_SETTINGS=1
  echo "==> Using the configured default workdir $resolved" >&2
}

# launch_secrets_retrieve: runs each configured retrieval the caller did not
# override and exports its value as PI_SANDBOX__SECRET__<NAME>, which the
# launcher's own --secret namespace scan then picks up. The value arrives on
# the helper's stdout and is never written to a file; the helper's own stderr
# goes to a private mode-0600 file that is kept after success and failure
# alike. Only the two pinned executables can run: coreutils' cat, and the
# keepass helper, accepted only from a Nix store path -- the store is immutable
# and written only by the build daemon, so a writable directory can never stand
# in for it.
# shellcheck disable=SC2329
launch_secrets_retrieve() {
  local name source count i next arg arg_count a value status stderr_file keepass_bin retrieved=0
  local -a args=() secret_cmd=()
  [ -e "$LAUNCH_SETTINGS_FILE" ] || return 0
  count="$(launch_config_count "$LAUNCH_SETTINGS_FILE" '.secrets | length')" || return 1
  i=0
  while [ "$i" -lt "$count" ]; do
    name="$(launch_config_value "$LAUNCH_SETTINGS_FILE" ".secrets[$i].name" "$LAUNCH_SETTINGS_FILE secrets[$i].name")" || return 1
    if launch_caller_secret_requested "$name"; then
      echo "==> $name: using the caller's --secret value; the configured retrieval is skipped" >&2
      i=$((i + 1))
      continue
    fi
    source="$(launch_config_value "$LAUNCH_SETTINGS_FILE" ".secrets[$i].source" "$LAUNCH_SETTINGS_FILE secrets[$i].source")" || return 1
    args=()
    arg_count="$(launch_config_count "$LAUNCH_SETTINGS_FILE" ".secrets[$i].args | length")" || return 1
    a=0
    while [ "$a" -lt "$arg_count" ]; do
      arg="$(launch_config_value "$LAUNCH_SETTINGS_FILE" ".secrets[$i].args[$a]" "$LAUNCH_SETTINGS_FILE secrets[$i].args[$a]")" || return 1
      arg="$(launch_config_expand "$arg" "$LAUNCH_SETTINGS_FILE secrets[$i].args[$a]")" || return 1
      args+=("$arg")
      a=$((a + 1))
    done
    case "$source" in
    keepass)
      keepass_bin="$KEEPASS_RETRIEVE_BIN"
      case "$keepass_bin" in
      /nix/store/*) ;;
      *)
        echo "error: refusing to run keepass-retrieve-secret from '$keepass_bin', which is not a Nix store path -- see flake.nix's start-agent prelude for where it comes from" >&2
        return 1
        ;;
      esac
      secret_cmd=("$keepass_bin")
      ;;
    cat)
      secret_cmd=("$CAT_BIN")
      ;;
    *)
      echo "error: $LAUNCH_SETTINGS_FILE secrets[$i]: invalid source '$source' (must be \"keepass\" or \"cat\")" >&2
      return 1
      ;;
    esac
    stderr_file="$(mktemp "$LAUNCH_SECRET_STDERR_DIR/start-agent-secret-${name}-XXXXXX")"
    status=0
    value="$("${secret_cmd[@]}" "${args[@]}" 2>"$stderr_file")" || status=$?
    if [ "$status" -ne 0 ]; then
      echo "error: failed to retrieve $name (source: $source, exit status $status) -- the tool's stderr is kept at $stderr_file for diagnosis and is never printed here" >&2
      return 1
    fi
    if [ -z "$value" ]; then
      echo "error: $name: retrieval returned an empty value (source: $source) -- the tool's stderr is kept at $stderr_file for diagnosis" >&2
      return 1
    fi
    printf -v "${LAUNCH_SECRET_ENV_PREFIX}${name}" '%s' "$value"
    export "${LAUNCH_SECRET_ENV_PREFIX}${name}"
    LAUNCH_RETRIEVED_SECRETS="$LAUNCH_RETRIEVED_SECRETS $name"
    retrieved=$((retrieved + 1))
    i=$((i + 1))
  done
  if [ "$retrieved" -gt 0 ]; then
    LAUNCH_RETRIEVED_SECRETS="${LAUNCH_RETRIEVED_SECRETS# }"
    echo "==> Retrieved $retrieved secret(s). Each helper's own stderr is kept at $LAUNCH_SECRET_STDERR_DIR/start-agent-secret-<NAME>-XXXXXX (mode 0600, never printed); delete those files when their diagnosis is no longer needed." >&2
  fi
}
