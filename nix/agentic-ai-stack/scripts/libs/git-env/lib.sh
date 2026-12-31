# Git environment forwarding into the sandbox.
#
# The payload runs with HOME=$PI_USER_HOME, so the invoking user's global git
# config is invisible there: git refused to operate in a shared directory it
# does not own, and `git commit` failed with "Author identity unknown". Both are
# fixed through GIT_CONFIG_* environment pairs (never a written .gitconfig),
# which is also why every name exported here is tracked for
# `sudo --preserve-env`.

# GIT_SAFE_DIR_ENV_VARS: every GIT_CONFIG_* name the helpers below export, so
# callers can fold them into a `sudo --preserve-env=...` list.
GIT_SAFE_DIR_ENV_VARS=()

# _git_env_var_track VAR: appends VAR to GIT_SAFE_DIR_ENV_VARS unless already
# listed.
# shellcheck disable=SC2329
_git_env_var_track() {
  local var="$1" seen
  for seen in "${GIT_SAFE_DIR_ENV_VARS[@]:-}"; do
    [ "$seen" = "$var" ] && return 0
  done
  # shellcheck disable=SC2034 # read by the script that sources this library
  GIT_SAFE_DIR_ENV_VARS+=("$var")
}

# _git_config_env_pair KEY VALUE: exports one GIT_CONFIG_KEY_i/GIT_CONFIG_VALUE_i
# pair, i being the current GIT_CONFIG_COUNT, bumps the count and tracks every
# exported name.
# shellcheck disable=SC2329
_git_config_env_pair() {
  local key="$1" value="$2" idx="${GIT_CONFIG_COUNT:-0}"
  export "GIT_CONFIG_KEY_${idx}=$key"
  export "GIT_CONFIG_VALUE_${idx}=$value"
  export GIT_CONFIG_COUNT=$((idx + 1))
  _git_env_var_track "GIT_CONFIG_KEY_${idx}"
  _git_env_var_track "GIT_CONFIG_VALUE_${idx}"
  _git_env_var_track GIT_CONFIG_COUNT
}

# git_safe_dir_env PATH...: registers every PATH as a safe.directory, so git
# accepts directories the sandboxed `pi` user does not own.
# shellcheck disable=SC2329
git_safe_dir_env() {
  local path
  # shellcheck disable=SC2034 # read by the script that sources this library
  GIT_SAFE_DIR_ENV_VARS=()
  for path in "$@"; do
    [ -n "$path" ] || continue
    _git_config_env_pair safe.directory "$path"
  done
}

# git_author_identity_env REPO_PATH [--optional]: forwards REPO_PATH's effective
# user.name/user.email. --optional warns instead of aborting when neither can be
# resolved (the DM persona's campaign folders are not git repositories).
# shellcheck disable=SC2329
git_author_identity_env() {
  local repo="${1:?git_author_identity_env requires a REPO_PATH}"
  local mode="${2:-}" name email
  case "$mode" in
  "" | --optional) ;;
  *)
    echo "error: git_author_identity_env: unknown argument: $mode" >&2
    exit 1
    ;;
  esac
  name="$(git -C "$repo" config --get user.name 2>/dev/null || true)"
  email="$(git -C "$repo" config --get user.email 2>/dev/null || true)"
  if [ -z "$name" ] || [ -z "$email" ]; then
    if [ "$mode" = "--optional" ]; then
      echo "warning: no git author identity could be resolved from $repo (user.name='$name', user.email='$email') -- continuing without forwarding one; a $(git commit) inside this session would fail with 'Author identity unknown' until $repo has a user.name/user.email configured." >&2
      return 0
    fi
    echo "error: cannot resolve a git author identity from $repo (user.name='$name', user.email='$email')." >&2
    echo "       The sandboxed 'pi' user runs with its own \$HOME, so your global git config is not visible inside the sandbox -- set the identity this repository should use, e.g.:" >&2
    echo "         git -C '$repo' config user.name 'Your Name'" >&2
    echo "         git -C '$repo' config user.email 'you@example.com'" >&2
    echo "       (or set both in your own ~/.gitconfig), then run this again." >&2
    exit 1
  fi
  _git_config_env_pair user.name "$name"
  _git_config_env_pair user.email "$email"
}
