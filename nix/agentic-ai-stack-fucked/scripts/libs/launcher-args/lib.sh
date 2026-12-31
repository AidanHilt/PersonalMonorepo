# The launcher's argument handling: the flag loop, and the two flags whose
# arguments are prepared host-side before any grant exists (--add, --clone).

# shellcheck disable=SC2329
add_extra() {
  local kind="$1" value="$2"
  if [ "$kind" = add ]; then ADD_PATHS+=("$value"); else CLONE_PATHS+=("$value"); fi
}

# validate_secret_name NAME: a --secret NAME has to be a usable environment
# variable name, checked at parse time -- before any grant or per-run state
# exists -- rather than failing later at `export`.
# shellcheck disable=SC2329
validate_secret_name() {
  local name="$1"
  if [[ ! "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    echo "error: --secret NAME must be a valid environment variable name (^[A-Za-z_][A-Za-z0-9_]*$), got: $name" >&2
    exit 1
  fi
}

# handle_add PATH: resolves PATH for the live-share grant that happens later.
# shellcheck disable=SC2329
handle_add() {
  local p="${1:?--add requires a PATH argument}"
  if [ ! -e "$p" ]; then
    echo "error: --add path does not exist: $p" >&2
    exit 1
  fi
  add_extra add "$(realpath "$p")"
}

# handle_clone URL: clones/fetches on the HOST, so host git credentials and
# ssh-agent are used rather than anything inside the sandbox, then treats the
# result exactly like --add.
# shellcheck disable=SC2329
handle_clone() {
  local url="${1:?--clone requires a URL argument}" repo_name clones_dir dest
  repo_name="$(basename "$url")"
  repo_name="${repo_name%.git}"
  if [ -z "$repo_name" ]; then
    echo "error: --clone could not derive a repo name from URL: $url" >&2
    exit 1
  fi
  clones_dir="${XDG_CACHE_HOME:-$HOME/.cache}/pi-sandbox/clones"
  mkdir -p "$clones_dir"
  dest="$clones_dir/$repo_name"
  if [ -d "$dest/.git" ]; then
    echo "==> --clone: $repo_name already cloned at $dest -- fetching only." >&2
    git -C "$dest" fetch
  else
    echo "==> --clone: cloning $url into $dest..." >&2
    git clone "$url" "$dest"
  fi
  add_extra clone "$dest"
}

# parse_args "$@": fills the launcher's flag variables and the --add/--clone/
# --secret arrays, then returns. Any unrecognized flag is a hard error rather
# than a silent no-op.
# shellcheck disable=SC2329
parse_args() {
  local secret_arg secret_name
  while [ $# -gt 0 ]; do
    case "$1" in
    --help | -h)
      print_help
      exit 0
      ;;
    --profile)
      PROFILE_FLAG="${2:?--profile requires an argument}"
      shift 2
      ;;
    --profile=*)
      PROFILE_FLAG="${1#--profile=}"
      shift
      ;;
    --audit)
      AUDIT_FLAG=1
      shift
      ;;
    --voice)
      VOICE_FLAG=1
      shift
      ;;
    --detached)
      DETACHED_FLAG=1
      shift
      ;;
    --name)
      NAME_FLAG="${2:?--name requires a NAME argument}"
      shift 2
      ;;
    --name=*)
      NAME_FLAG="${1#--name=}"
      shift
      ;;
    --resume)
      RESUME_FLAG=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --add)
      handle_add "${2:?--add requires a PATH argument}"
      shift 2
      ;;
    --add=*)
      handle_add "${1#--add=}"
      shift
      ;;
    --clone)
      handle_clone "${2:?--clone requires a URL argument}"
      shift 2
      ;;
    --clone=*)
      handle_clone "${1#--clone=}"
      shift
      ;;
    --workdir)
      WORKDIR_FLAG="${2:?--workdir requires a PATH argument}"
      shift 2
      ;;
    --workdir=*)
      WORKDIR_FLAG="${1#--workdir=}"
      shift
      ;;
    --secret)
      secret_arg="${2:?--secret requires a NAME=VALUE argument}"
      secret_name="${secret_arg%%=*}"
      if [ -z "$secret_name" ] || [ "$secret_arg" = "${secret_arg#*=}" ]; then
        echo "error: --secret requires a NAME=VALUE argument with a non-empty NAME (got: $secret_arg)" >&2
        exit 1
      fi
      validate_secret_name "$secret_name"
      SECRET_ARGS+=("$secret_arg")
      shift 2
      ;;
    --secret=*)
      secret_arg="${1#--secret=}"
      secret_name="${secret_arg%%=*}"
      if [ -z "$secret_name" ] || [ "$secret_arg" = "${secret_arg#*=}" ]; then
        echo "error: --secret requires a NAME=VALUE argument with a non-empty NAME (got: $secret_arg)" >&2
        exit 1
      fi
      validate_secret_name "$secret_name"
      SECRET_ARGS+=("$secret_arg")
      shift
      ;;
    *)
      echo "error: unrecognized argument: $1" >&2
      exit 1
      ;;
    esac
  done
}
