#!/usr/bin/env bash
# nix run $PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack#start-agent
set -euo pipefail

# --- PERSONAL_MONOREPO_LOCATION / lib-common.sh ----------------------------
# gen-profile.sh, profiles/*.base.json, and config/agent*/ are all read
# directly from the checkout (not re-packaged into the Nix store the way
# this script itself is, via flake.nix's writeShellApplication). gen-profile.sh
# and the base profiles are read directly off disk by this script (running as
# the invoking user), so no `pi`-readability is needed for those two.
# config/agent*/ is instead streamed in via a tar pipe (see tar_copy_to_pi
# below), so it doesn't need to be `pi`-readable in place either.
#
# Sources lib-common.sh for STACK_DIR/SESSIONS_ROOT/FIXED_AGENT_DIR/
# PI_USER_HOME/NIX_COMMAND_HOME/HELM_CHARTS_DIR and the
# resolve_or_die/resolve_stack_bin/
# validate_run_name/nono_state_dir/nono_state_wipe_preserving_audit/
# resolve_ca_bundle/agent_dir_for/share_*/profile_flag_write/
# git_safe_dir_env/git_author_identity_env/helm_seed_repositories helpers.
: "${PERSONAL_MONOREPO_LOCATION:?PERSONAL_MONOREPO_LOCATION must point at the monorepo checkout}"
# shellcheck source=lib-common.sh
# shellcheck disable=SC1091
source "$PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack/scripts/lib-common.sh"
# shellcheck disable=SC2153 # STACK_DIR is set by the lib-common.sh
# source above, not a misspelling of STATE_DIR (defined much further
# down in this script).
GEN_PROFILE_SH="$STACK_DIR/scripts/gen-profile.sh"
# BASE_PROFILE/CONFIG_AGENT_DIR/AGENT_DIR are PER-PROFILE and are resolved
# together, from PROFILE_FLAG, in the single case block after argument
# parsing below -- so the four things that differ between profiles (nono
# base profile, agent config tree, agent dir, and the DM-specific skips
# further down) are all keyed off one validated flag.
CONFIG_WEB_SEARCH="$STACK_DIR/config/web-search.json"
GO_CACHE_DIR="/var/lib/pi/Library/Caches"
GO_PATH_DIR="$FIXED_PI_HOME/go"
# picrophone's voice socket directory: the extension binds
# <tmpdir>/picrophone/stt-<pid>-<time>.sock and Picrophone.app connects to it
# from outside the sandbox. Both base profiles grant bind on DIRECT children
# of this one directory, macOS only (filesystem.unix_socket_dir_bind), which
# is why the directory itself has to exist, pi-owned, before nono starts.
PICROPHONE_SOCKET_DIR="/tmp/picrophone"

PROFILE_FLAG="work"
AUDIT_FLAG=0
DETACHED_FLAG=0
# picrophone's voice opt-in: macOS only, foreground only, and DEFAULT OFF.
# The sandbox cannot launch Picrophone.app at all; this flag starts the
# host-side voice-launch-helper and grants the generated profile connect
# access to exactly one per-session socket (see print_help's --voice note).
VOICE_FLAG=0
NAME_FLAG=""
RESUME_FLAG=0
DRY_RUN=0
WORKDIR_FLAG=""
ADD_PATHS=()
CLONE_PATHS=()
SECRET_ARGS=() # "NAME=VALUE" pairs from --secret, applied after the namespace scan

print_help() {
  cat <<'EOF'
Usage: start-agent.sh [FLAGS]

Starts one nono-sandboxed `pi` session as the untrusted `pi` user (nix run
.#start-agent). See IMPLEMENTERS.md's "Launcher and approval helper"
section for the full architecture writeup.

Flags:
  --profile work|dm          Which flake-owned nono profile (and so which
                             agent config tree, agent dir, and network/
                             command policy) to use. Default "work":
                             coding sessions against the monorepo, with
                             the Nix daemon, GitHub/Go/exa egress and the
                             mediated `nix` command. "dm": a Pathfinder
                             2e planning assistant, whose workdir is a
                             campaign folder, with NO Nix access (no
                             daemon socket, no mediated `nix`, no Go
                             toolchain env) and only the PF2 reference
                             sites allow-listed. The two profiles keep
                             completely separate PI_CODING_AGENT_DIRs
                             (see "Idempotent per-run seeding" below) but
                             share one auth.json and one
                             extensions/skills bundle.
  --workdir PATH             Use PATH as this session's live-shared
                             workdir (nono's own "workdir") instead of
                             the invoking shell's current directory. Goes
                             through exactly the same share_path_check
                             gate as `$(pwd)` does. Used by
                             nix/scripts' start-dm-agent to point the
                             session at a campaign folder while nix itself
                             still runs from the stack flake.
  --audit                    Pass `--audit-integrity` to `nono run`.
  --voice                    Enable picrophone's `/voice` for this session
                             (macOS only, foreground only -- refused
                             outright on any other OS and with
                             --detached). DEFAULT OFF. The sandboxed
                             process cannot start Picrophone.app itself, so
                             this launch starts a small host-side helper
                             (`voice-launch-helper`) as YOU, on a private
                             per-session Unix socket, and the generated
                             profile is granted connect access to exactly
                             that socket. `/voice` sends one
                             token-authenticated request per launch; the
                             helper runs /usr/bin/open on the pinned
                             pi-extra-extensions Picrophone.app bundle and
                             never takes an executable or an app path from
                             the request.
                             The sandbox keeps NO LaunchServices access: the
                             helper, not the sandbox, launches the app, so
                             `open_urls` brokering is untouched. A voice
                             launch also grants YOU two PERSISTENT ACL
                             entries on /tmp/picrophone -- search on the
                             directory, plus write inherited by (only) the
                             sockets `pi` binds inside it -- because
                             Picrophone.app reaches that socket from outside
                             the sandbox. They survive the session, and a
                             launch without --voice neither adds nor removes
                             them; see README.md's "Voice input".
                             Nothing is recorded per run: `nix run .#shell`
                             never carries voice, and `/voice` there reports
                             the actionable warning instead.
  --detached                 Pass `--detached` to `nono run`: the session
                             (and its approval helper) outlive this
                             launcher process -- see "Detached sessions"
                             below. Use the `attach`/`ps`/`stop` wrappers
                             to interact with it.
  --add PATH                 An existing host file or directory, shared
                             LIVE (not copied) read-write at its real
                             host path -- see "Live file sharing" below
                             for what gets refused and how it's torn
                             down (repeatable).
  --clone URL                A URL cloned on the HOST (so host git
                             credentials/ssh-agent are used, not anything
                             inside the sandbox) and then handled exactly
                             like --add (repeatable).
  --secret NAME=VALUE        Inject an already-decrypted secret as an env
                             var into the `pi` process (repeatable). Never
                             appears in argv/`ps` -- see "Secrets" below.
                             The NAME is also allow-listed in the
                             generated nono profile for this launch (names
                             only, never values) so nono's own
                             environment filter doesn't strip it --
                             inside the session the secret is visible
                             under its BARE name.
  --name NAME                Session name ROOT (nono's own `--name` is
                             actually NAME-<unix-timestamp>, so repeated
                             launches get distinct nono sessions), and the
                             per-session /tmp bookkeeping directory name
                             ($PI_STACK_SESSIONS_ROOT/NAME-<timestamp>/,
                             default root /tmp/pi-sessions). Default root:
                             "pi". NOTE: this profile's own shared
                             PI_CODING_AGENT_DIR (/var/lib/pi/.pi/agent
                             for work, /var/lib/pi/.pi/agent-dm for dm --
                             see "Idempotent per-run seeding / --resume"
                             below) is what
                             actually makes `--resume` meaningful now --
                             it is the SAME directory for every --name of
                             that profile,
                             not something this flag selects between.
  --resume                   Forwarded to `pi` itself as `--resume` (pi's
                             own session picker) -- unrelated to nono's own
                             session concept. Mutually exclusive with
                             --name (matches the old container-era
                             semantics).
  --dry-run                  Print the resolved `nono run` command (secret
                             VALUES redacted, names shown) and the paths
                             that would be live-shared, and the ACL
                             actions that would be run for them, then
                             exit. No directories are created, no
                             approval helper is started, no sudo/nono/
                             setfacl/chmod commands run.
  --help, -h                 Show this help and exit.

Environment variables:
  PI_SANDBOX__SECRET__<NAME>  Same as --secret NAME=VALUE (scanned first;
                               a --secret flag with the same NAME wins).
  PERSONAL_MONOREPO_LOCATION   Path to the monorepo checkout (required).
  PI_STACK_NONO_BIN, PI_STACK_PI_BIN, PI_STACK_JQ_BIN,
  PI_STACK_APPROVAL_HELPER_BIN, PI_STACK_VOICE_LAUNCH_HELPER_BIN
                               Absolute store paths for nono/pi/jq/the
                               approval helper/the voice launch helper, set
                               automatically by flake.nix's apps.start-agent
                               wrapper (this
                               flake provisions nono+pi itself, from
                               nixpkgs-unstable). Only needed manually if
                               running this script directly instead of via
                               'nix run .#start-agent' -- otherwise falls
                               back to 'command -v' with a warning.
  PI_STACK_CA_BUNDLE           Explicit override for the host CA bundle
                               granted (read-only, parent directory) into
                               the session and exported as SSL_CERT_FILE/
                               NIX_SSL_CERT_FILE/NODE_EXTRA_CA_CERTS --
                               see resolve_ca_bundle's own comment above
                               for the full resolution order (falls back
                               through NIX_SSL_CERT_FILE, SSL_CERT_FILE,
                               then the usual system bundle paths).
  PI_STACK_EXTRA_PKGS,
  PI_STACK_EXTRA_PATH          Space-separated store paths of flake.nix's
                               ad-hoc `extraPackages` list (currently just
                               coreutils) and the corresponding bin/ PATH
                               (pkgs.lib.makeBinPath), set automatically by
                               flake.nix's apps.start-agent wrapper. The
                               packages are read-granted the same way
                               PI_STACK_PI_BIN is, and the PATH is
                               prepended onto the sandboxed `pi` process's
                               PATH. Tolerated unset.

Live file sharing (workdir, --add, --clone):
  Your current working directory (nono's own "workdir") -- or --workdir
  PATH, when given -- and every
  --add/--clone extra are shared LIVE and read-write at their REAL host
  path -- not copied anywhere -- via ACLs (POSIX ACLs/setfacl on Linux,
  NFSv4-style ACLs/chmod +a on macOS). A path is refused outright (before anything is granted, for ANY of the paths
  involved) if it's "/", your entire $HOME, or not owned by you. At
  shutdown -- this launcher's own exit (foreground), the detached
  wrapper once the session ends (detached), or `nix run .#stop -- <name>`
  -- every granted path has `pi`-left-behind file ownership normalized
  back to you and its ACL entries removed, which requires an interactive
  `sudo` prompt (unless another still-running session also needs that
  same path, in which case it's left alone). If a launch is interrupted
  before that teardown runs (e.g. a crash), run `nix run .#stop --
  <name>` afterwards to finish restoring ownership/ACLs. A git repo
  shared this way is also registered as a `safe.directory` for both you
  and `pi`, and your effective author identity for it (user.name/
  user.email, resolved from that repo's own config plus your git config)
  is forwarded into the sandbox -- both via GIT_CONFIG_* env vars, never a
  written .gitconfig -- since git refuses to operate in a directory it
  doesn't own by default, and the sandboxed `pi` user's own $HOME means
  your global git config is not readable there. Under --profile dm that
  author-identity lookup is best-effort only (a campaign folder is not a
  git repository): a missing identity warns and the launch continues.

Idempotent per-run seeding / --resume:
  Every launch re-syncs THIS PROFILE's own persistent agent dir --
  /var/lib/pi/.pi/agent/ for work, /var/lib/pi/.pi/agent-dm/ for dm --
  (PI_CODING_AGENT_DIR, the same directory for every --name of that
  profile) from config/agent/ or config/agent-dm/ respectively, plus the
  pi-extra-extensions/pi-extra-skills build
  outputs -- but it only ever ADDS/overwrites those specific files, never
  deletes that directory first. So anything `pi` itself persists there
  (its own session history, included) survives across EVERY launch of
  that profile,
  whatever --name is given -- that's what makes --resume meaningful.
  The two profiles never share an agent dir (work's own tree is not
  touched by a dm launch), but they DO share one auth.json (the dm agent
  dir's auth.json is a symlink to /var/lib/pi/.pi/auth.json, see
  IMPLEMENTERS.md) and one extensions/skills bundle.
  --name only affects the nono session name/this launch's own transient
  /tmp bookkeeping (its recorded workdir/--add/--clone paths), which are
  re-shared/merged per --name root as before.

Detached sessions:
  --detached starts TWO things that outlive this launcher process, both
  via `setsid`:
    - the approval helper, run as YOU (the invoking user), not `pi` --
      this is required so it inherits your $TMUX for its `--ui auto`
      tmux-prompter fallback (a helper run as `pi` could never reach your
      tmux server). It fails loudly and non-zero if no usable prompter
      can be found -- see "Approvals over SSH / headless hosts" below.
    - a supervisor (runs as `pi`, logging to
      $PI_STACK_SESSIONS_ROOT/<name>-<timestamp>/supervisor.log, default
      /tmp/pi-sessions/...) that generates the profile,
      runs `nono run --detached`, then polls `nono ps` until the session
      is gone.
  This launcher process waits briefly to confirm the approval helper
  actually came up (and prints its log location) before returning --
  i.e. before "detaching" in the user-visible sense -- and exits non-zero
  with a clear error if it didn't.

Approvals over SSH / headless hosts:
  The approval helper's `--ui auto` selection NEVER silently falls back to
  denying every approval any more. On Linux, it only uses a desktop
  dialog (kdialog) when DISPLAY/WAYLAND_DISPLAY is set AND you are not in
  an SSH session; otherwise it only uses tmux, and only if $TMUX is
  already set (i.e. you are running this command from inside a tmux
  session). If neither is available, the helper refuses to start at all
  and prints an actionable error -- start tmux first (e.g.
  `tmux new -s pi`), then run `start-agent.sh` from inside
  that tmux session, so approvals show up as a tmux command-prompt
  (y/n/s) you can answer. The helper's own prompt timeout (55s) is kept
  below the 60s `timeout_secs` the nono profiles set for the webhook
  backend, so a slow answer still resolves (even to a deny, with a logged
  reason) before nono itself gives up waiting.

See README.md and IMPLEMENTERS.md for the full writeup.
EOF
}

add_extra() {
  local kind="$1" value="$2"
  if [ "$kind" = add ]; then ADD_PATHS+=("$value"); else CLONE_PATHS+=("$value"); fi
}

validate_secret_name() {
  local name="$1"
  if [[ ! "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    echo "error: --secret NAME must be a valid environment variable name (^[A-Za-z_][A-Za-z0-9_]*$), got: $name" >&2
    exit 1
  fi
}

handle_add() {
  local p="${1:?--add requires a PATH argument}"
  if [ ! -e "$p" ]; then
    echo "error: --add path does not exist: $p" >&2
    exit 1
  fi
  add_extra add "$(realpath "$p")"
}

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

case "$PROFILE_FLAG" in
work)
  BASE_PROFILE="$STACK_DIR/profiles/work.base.json"
  CONFIG_AGENT_DIR="$STACK_DIR/config/agent"
  ;;
dm)
  BASE_PROFILE="$STACK_DIR/profiles/dm.base.json"
  CONFIG_AGENT_DIR="$STACK_DIR/config/agent-dm"
  ;;
*)
  echo "error: --profile only supports 'work' and 'dm' (got: $PROFILE_FLAG)" >&2
  exit 1
  ;;
esac
AGENT_DIR="$(agent_dir_for "$PROFILE_FLAG")"

# Voice is a macOS mechanism and its helper must share this launcher's
# lifetime, so the combination is refused rather than silently narrowed.
if [ "$VOICE_FLAG" = "1" ] && [ "$(uname -s)" != "Darwin" ]; then
  echo "error: --voice is macOS-only ($(uname -s) is not Darwin) -- picrophone has no implementation here, so this launcher refuses it rather than starting a session with an unclear grant. Drop the flag for this run." >&2
  exit 1
fi
if [ "$VOICE_FLAG" = "1" ] && [ "$DETACHED_FLAG" = "1" ]; then
  echo "error: --voice cannot be combined with --detached -- the voice launch helper is tied to this launcher process and is torn down with it, so a detached session would lose voice as soon as this process exits. Run the voice session in the foreground." >&2
  exit 1
fi
if [ "$RESUME_FLAG" = "1" ] && [ -n "$NAME_FLAG" ]; then
  echo "error: --resume and --name are mutually exclusive." >&2
  exit 1
fi

SESSION_NAME_ROOT="${NAME_FLAG:-pi}"
DATE="$(date +%s)"
SESSION_NAME="${SESSION_NAME_ROOT}-${DATE}"
validate_run_name "$SESSION_NAME"
echo "==> Session name: $SESSION_NAME" >&2

WORKDIR="$(share_path_check "${WORKDIR_FLAG:-$(pwd)}")"
CHECKED_ADD_PATHS=()
for add_path in "${ADD_PATHS[@]:-}"; do
  [ -n "$add_path" ] || continue
  CHECKED_ADD_PATHS+=("$(share_path_check "$add_path")")
done
ADD_PATHS=("${CHECKED_ADD_PATHS[@]:-}")
CHECKED_CLONE_PATHS=()
for clone_path in "${CLONE_PATHS[@]:-}"; do
  [ -n "$clone_path" ] || continue
  CHECKED_CLONE_PATHS+=("$(share_path_check "$clone_path")")
done
CLONE_PATHS=("${CHECKED_CLONE_PATHS[@]:-}")
SHARE_PATHS=("$WORKDIR")
for add_path in "${ADD_PATHS[@]:-}"; do
  [ -n "$add_path" ] || continue
  SHARE_PATHS+=("$add_path")
done
for clone_path in "${CLONE_PATHS[@]:-}"; do
  [ -n "$clone_path" ] || continue
  SHARE_PATHS+=("$clone_path")
done

git_safe_dir_env "${SHARE_PATHS[@]}"
GIT_IDENTITY_MODE=""
[ "$PROFILE_FLAG" = "dm" ] && GIT_IDENTITY_MODE="--optional"
# shellcheck disable=SC2086 # intentionally unquoted: empty means "no flag"
git_author_identity_env "$WORKDIR" $GIT_IDENTITY_MODE

# --- Secrets: namespace scan first, then --secret flags (flags win) -------
# Collected as real exported env vars on THIS process (never as `-e`/argv
# tokens anywhere), then threaded through `sudo --preserve-env=<names>`
# below -- never via argv, since that is visible via `ps`.
SECRET_NAMES=()
# `${!PREFIX@}` instead of `compgen -v`: writeShellApplication's bash is
# bashNonInteractive (no readline), which has no compgen builtin.
for var_name in "${!PI_SANDBOX__SECRET__@}"; do
  [ -n "$var_name" ] || continue
  secret_name="${var_name#PI_SANDBOX__SECRET__}"
  export "$secret_name=${!var_name}"
  SECRET_NAMES+=("$secret_name")
done

for secret_arg in "${SECRET_ARGS[@]:-}"; do
  [ -n "$secret_arg" ] || continue
  secret_name="${secret_arg%%=*}"
  secret_value="${secret_arg#*=}"
  export "$secret_name=$secret_value"
  SECRET_NAMES+=("$secret_name")
done

ALLOW_VAR_NAMES=()
ALLOW_VAR_ARGS=()
while IFS= read -r secret_name; do
  ALLOW_VAR_NAMES+=("$secret_name")
  ALLOW_VAR_ARGS+=(--allow-var "$secret_name")
done < <(printf '%s\n' "${SECRET_NAMES[@]:-}" | awk 'NF && !seen[$0]++')

PRESERVE_LIST="PI_CODING_AGENT_DIR,XDG_STATE_HOME"
for secret_name in "${SECRET_NAMES[@]:-}"; do
  [ -n "$secret_name" ] || continue
  PRESERVE_LIST="$PRESERVE_LIST,$secret_name"
done
for git_safe_dir_var in "${GIT_SAFE_DIR_ENV_VARS[@]:-}"; do
  [ -n "$git_safe_dir_var" ] || continue
  PRESERVE_LIST="$PRESERVE_LIST,$git_safe_dir_var"
done

NONO_BIN="$(resolve_stack_bin PI_STACK_NONO_BIN nono)"
PI_BIN="$(resolve_stack_bin PI_STACK_PI_BIN pi)"
JQ_BIN="$(resolve_stack_bin PI_STACK_JQ_BIN jq)"
APPROVAL_HELPER_BIN="$(resolve_stack_bin PI_STACK_APPROVAL_HELPER_BIN approval-helper)"

READ_ROOTS=("$PI_BIN")
for optional_tool in agent-validate agent-plan-create; do
  if tool_path="$(command -v "$optional_tool" 2>/dev/null)"; then
    READ_ROOTS+=("$(readlink -f "$tool_path")")
  fi
done

EXTRA_PKGS="${PI_STACK_EXTRA_PKGS:-}"
for extra_pkg in $EXTRA_PKGS; do
  [ -n "$extra_pkg" ] || continue
  READ_ROOTS+=("$extra_pkg")
done
EXTRA_PATH="${PI_STACK_EXTRA_PATH:-}"

# CA bundle: the sandbox has no default CA trust store reachable inside
# it -- see resolve_ca_bundle above. Its PARENT directory (not the bundle
# file itself) is granted via --read, since it's unverified whether nono
# profiles accept single-file grants (see IMPLEMENTERS.md).
CA_MODE=""
[ "$DRY_RUN" = "1" ] && CA_MODE="dry-run"
CA_BUNDLE="$(resolve_ca_bundle "$CA_MODE")"
CA_BUNDLE_DIR="$(dirname "$CA_BUNDLE")"
READ_ROOTS+=("$CA_BUNDLE_DIR")

READ_ROOT_ARGS=()
for root in "${READ_ROOTS[@]}"; do
  READ_ROOT_ARGS+=(--read "$root")
done

EXEC_DIRS=()
if GIT_BIN="$(command -v git 2>/dev/null)"; then
  GIT_BIN="$(readlink -f "$GIT_BIN")"
  GIT_PKG_DIR="$(dirname "$(dirname "$GIT_BIN")")"
  if [ -d "$GIT_PKG_DIR/libexec/git-core" ]; then
    EXEC_DIRS+=("$GIT_PKG_DIR/libexec/git-core")
  fi
fi

EXEC_DIR_ARGS=()
for exec_dir in "${EXEC_DIRS[@]:-}"; do
  [ -n "$exec_dir" ] || continue
  EXEC_DIR_ARGS+=(--exec-dir "$exec_dir")
done

PRESERVE_LIST="$PRESERVE_LIST,SSL_CERT_FILE,NIX_SSL_CERT_FILE,NODE_EXTRA_CA_CERTS"
# GOCACHE/GOPATH are exported (and preserved) for the work profile only --
# the DM profile declares no Go toolchain at all, so it gets neither the
# directories, the --add grant below, nor these env entries.
if [ "$PROFILE_FLAG" != "dm" ]; then
  PRESERVE_LIST="$PRESERVE_LIST,GOCACHE,GOPATH"
fi

if [ "$DRY_RUN" = "1" ]; then
  echo "==> --dry-run: no directories created, no helper started, no sudo/nono/setfacl/chmod commands run." >&2
  echo "Resolved (illustrative -- the real webhook URL/profile path are only known once this actually runs):" >&2
  echo "  nono:                $NONO_BIN" >&2
  echo "  pi:                  $PI_BIN" >&2
  echo "  session name:        $SESSION_NAME" >&2
  echo "  profile:             $PROFILE_FLAG" >&2
  echo "  base profile:        $BASE_PROFILE" >&2
  echo "  agent config tree:   $CONFIG_AGENT_DIR" >&2
  echo "  agent dir (PI_CODING_AGENT_DIR): $AGENT_DIR" >&2
  echo "  workdir (live-shared): $WORKDIR${WORKDIR_FLAG:+ (from --workdir)}" >&2
  echo "  nono process HOME:   $HOME (inherited untouched -- nono's own environment is never rewritten)" >&2
  echo "  payload HOME:        $PI_USER_HOME (the 'pi' user's own home; assigned to the command nono launches, never to nono itself. The invoking user's HOME=$HOME stays host-side only.)" >&2
  echo "  read roots:          ${READ_ROOTS[*]}" >&2
  echo "  voice socket dir:    $PICROPHONE_SOCKET_DIR (macOS only: would be created pi-owned, mode 0700, before nono starts -- both profiles grant bind on its direct children)" >&2
  if [ "$VOICE_FLAG" = "1" ]; then
    echo "  voice:               ON (macOS) -- would start the host-side voice-launch-helper as you, then grant the generated profile connect access to its one per-session socket; /voice then launches Picrophone.app through it (the sandbox keeps NO LaunchServices access)" >&2
    echo "  voice socket ACLs:   /bin/chmod +a 'user:$(id -un) allow search' $PICROPHONE_SOCKET_DIR; /bin/chmod +a 'user:$(id -un) allow write,file_inherit,only_inherit' $PICROPHONE_SOCKET_DIR (persistent -- no launch removes them, including one without --voice)" >&2
  else
    echo "  voice:               off (no host-side launch helper is started; /voice reports an actionable warning)" >&2
  fi
  echo "  CA bundle:           $CA_BUNDLE (parent dir $CA_BUNDLE_DIR read-granted)" >&2
  echo "  extra packages:      ${EXTRA_PKGS:-<none>}" >&2
  echo "  helm (HELM_*):       config=$HELM_CONFIG_HOME cache=$HELM_CACHE_HOME data=$HELM_DATA_HOME (from the profile's environment.set_vars); $HELM_REPOSITORY_CONFIG seeded from $HELM_CHARTS_DIR's Chart.lock files if it doesn't exist yet" >&2
  echo "  exec dirs (command_policies.executable_dirs): ${EXEC_DIRS[*]:-<none>}" >&2
  echo "  extra PATH prefix:   ${EXTRA_PATH:-<none>}" >&2
  echo "  --add (live-shared): ${ADD_PATHS[*]:-<none>}" >&2
  echo "  --clone (live-shared, as --add): ${CLONE_PATHS[*]:-<none>}" >&2
  echo "  secrets (names only, values redacted): ${SECRET_NAMES[*]:-<none>}" >&2
  echo "  allow-listed into profile.json environment.allow_vars (names only): ${ALLOW_VAR_NAMES[*]:-<none>}" >&2
  GIT_IDENTITY_NOTE=""
  [ "$PROFILE_FLAG" = "dm" ] && GIT_IDENTITY_NOTE=" (best-effort under --profile dm: a missing identity only warns)"
  echo "  git config (GIT_CONFIG_* env): safe.directory for every shared path, plus the author identity (user.name/user.email) resolved from $WORKDIR$GIT_IDENTITY_NOTE" >&2
  echo >&2
  echo "Live-sharing actions that would be run for each of: ${SHARE_PATHS[*]}" >&2
  case "$(uname -s)" in
  Linux)
    echo "  setfacl -R -m u:pi:rwX <path>; on directories also: find <path> -type d -exec setfacl -m d:u:pi:rwX {} +; find <path> -type d -exec setfacl -m d:u:$(id -un):rwX {} +" >&2
    echo "  setfacl -m u:pi:x <each parent dir of <path>, up to (excluding) '/'>" >&2
    ;;
  Darwin)
    echo "  chmod -R +a 'user:pi allow ...' <path>; chmod -R +a 'user:$(id -un) allow ...' <path>" >&2
    echo "  chmod +a 'user:pi allow search' <each parent dir of <path>, up to (excluding) '/'>" >&2
    ;;
  esac
  echo >&2
  echo "Resolved command (would run as the 'pi' user):" >&2
  nono_run_line="  $NONO_BIN run --profile $SESSIONS_ROOT/$SESSION_NAME/profile.json --allow-cwd"
  [ "$AUDIT_FLAG" = "1" ] && nono_run_line="$nono_run_line --audit-integrity"
  [ "$DETACHED_FLAG" = "1" ] && nono_run_line="$nono_run_line --detached"
  nono_run_line="$nono_run_line --name $SESSION_NAME --"
  payload_line="sh -c \"export HOME=\\\"$PI_USER_HOME\\\"; exec \\\"\$@\\\"\" sh $PI_BIN"
  [ "$RESUME_FLAG" = "1" ] && payload_line="$payload_line --resume"
  {
    echo "  sudo -u pi --preserve-env=$PRESERVE_LIST -- \\"
    echo "    sh -c \"cd \\\"\$1\\\"; shift; export PATH=\\\"${EXTRA_PATH:+$EXTRA_PATH:}\$PATH\\\"; exec \\\"\$@\\\"\" sh $WORKDIR \\"
    echo "    $nono_run_line \\"
    echo "      $payload_line"
  } >&2
  exit 0
fi

RUN_DIR="$SESSIONS_ROOT/$SESSION_NAME"
STATE_DIR="$RUN_DIR/state"
NONO_STATE_DIR="$(nono_state_dir)"

if [ -d "$NONO_STATE_DIR" ]; then
  if nono_any_session_running "$NONO_BIN" "$NONO_STATE_DIR"; then
    echo "==> Other session(s) already live against $NONO_STATE_DIR -- not wiping it before this launch." >&2
  else
    echo "==> No live sessions -- wiping shared nono state dir $NONO_STATE_DIR before launch (preserving nono/audit)..." >&2
    nono_state_wipe_preserving_audit "$NONO_STATE_DIR"
  fi
fi

tar_copy_to_pi() {
  local src="$1" dest="$2"
  sudo -u pi mkdir -p "$dest"
  if [ -d "$src" ]; then
    tar -cf - -C "$src" . | sudo -u pi tar -xf - -C "$dest"
  else
    tar -cf - -C "$(dirname "$src")" "$(basename "$src")" | sudo -u pi tar -xf - -C "$dest"
  fi
}

# seed_bundle_as_pi: lays a built bundle (pi-extra-extensions,
# pi-extra-skills) into a pi-owned directory, keeping the source's file modes
# -- the store's exec bits are what make picrophone's helper and
# Picrophone.app's binary runnable once seeded (see IMPLEMENTERS.md, "Voice
# input (picrophone, macOS only)").
seed_bundle_as_pi() {
  local src="$1" dest="$2"
  sudo -u pi mkdir -p "$dest"
  # A destination left read-only by an interrupted seed blocks the copy.
  sudo -u pi chmod -R u+w "$dest"
  # --preserve=mode carries the exec bits onto the copy, and restores them on
  # a destination file that already exists without them.
  sudo -u pi cp -R --preserve=mode "$src/." "$dest/"
  # Store modes are read-only and this directory is reseeded in place on every
  # launch. File modes are not part of a Mach-O code signature.
  sudo -u pi chmod -R u+w "$dest"
}

# write_as_pi: pipes $2's contents into a pi-owned file at $1 (the
# invoking user never needs write access into /var/lib/pi for this --
# only `tee`, running as `pi`, does).
write_as_pi() {
  # shellcheck disable=SC2024 # intentional: the invoking user's shell
  # opens $2 for reading before exec'ing sudo -- `pi` never needs read
  # access to it, only `tee`'s write to $1 runs as `pi`.
  sudo -u pi tee "$1" <"$2" >/dev/null
}

# --- picrophone's socket directory (macOS only) -------------------------
# Picrophone.app runs OUTSIDE the nono profile, in the invoking user's GUI
# session, and the socket `pi` binds in this directory carries no
# authentication. So the directory stays pi-owned mode 0700 -- nothing else
# may create a socket there or reach one -- plus, for a voice launch,
# EXACTLY two macOS ACL entries for the invoking user: search on the
# directory, and write inherited by (only) the children created in it, since
# the app's connect(2) needs write on the socket itself. Mode 0700 alone can
# never be enough: those bits describe the owner (pi), and the invoking user
# is somebody else.
#
# Both ACL primitives go through `sudo -u pi` (the directory's owner, so the
# only identity that may change its ACL without root) and use absolute /bin
# paths: only macOS's own chmod speaks -a/+a/-a#, and only macOS's own ls
# prints entries in the "<index>: <principal> allow|deny <perms>" form parsed
# below. GNU variants on PATH differ.

# picrophone_socket_dir_acl_list DIR: DIR's ACL entries, one per line.
picrophone_socket_dir_acl_list() {
  sudo -u pi /bin/ls -lde "$1" | awk '/^[[:space:]]*[0-9]+:/'
}

# picrophone_socket_dir_acl OP SPEC DIR: one ACL operation on DIR.
picrophone_socket_dir_acl() {
  sudo -u pi /bin/chmod "$1" "$2" "$3"
}

# picrophone_socket_dir_acl_normalize PERMS: PERMS' permission tokens, sorted
# and comma-joined, so an entry's own token order never decides whether it
# already matches the shape this launcher wants.
picrophone_socket_dir_acl_normalize() {
  local perms="${1:-}" token normalized=""
  while IFS= read -r token; do
    [ -n "$token" ] || continue
    normalized="${normalized:+$normalized,}$token"
  done < <(printf '%s\n' "$perms" | tr ',' '\n' | sort)
  printf '%s\n' "$normalized"
}

# picrophone_socket_dir_acl_specs: the two permission lists the app's side of
# the socket needs, and nothing else. `search` traverses the directory;
# `write,file_inherit,only_inherit` puts an inherited write ACE on every child
# `pi` creates in it (the only thing making the unauthenticated socket
# reachable) while only_inherit keeps that write off the directory itself.
picrophone_socket_dir_acl_specs() {
  printf '%s\n' "search"
  printf '%s\n' "write,file_inherit,only_inherit"
}

# picrophone_socket_dir_acl_desired: the specs above, normalized and sorted --
# the exact shape the invoking user's entries on DIR must have.
picrophone_socket_dir_acl_desired() {
  local spec
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    picrophone_socket_dir_acl_normalize "$spec"
  done < <(picrophone_socket_dir_acl_specs) | sort
}

# picrophone_socket_dir_acl_current DIR INVOKER: INVOKER's entries on DIR,
# normalized and sorted (a duplicated entry therefore shows up twice, which is
# exactly what makes a repeat run detectable as not-yet-idempotent).
picrophone_socket_dir_acl_current() {
  local dir="$1" invoker="$2" entry principal perms
  while IFS= read -r entry; do
    principal="$(printf '%s\n' "$entry" | awk '{ print $2 }')"
    [ "$principal" = "user:$invoker" ] || continue
    case "$entry" in
    *" deny "*) continue ;;
    esac
    perms="$(printf '%s\n' "$entry" | awk '{ print $4 }')"
    picrophone_socket_dir_acl_normalize "$perms"
  done < <(picrophone_socket_dir_acl_list "$dir") | sort
}

# picrophone_socket_dir_acl_strip DIR INVOKER: deletes every ACL entry DIR
# carries for INVOKER (there should be none, or exactly the two this launcher
# adds) and leaves every other principal alone. Descending index order,
# because deleting an entry renumbers the ones after it.
picrophone_socket_dir_acl_strip() {
  local dir="$1" invoker="$2" index
  while IFS= read -r index; do
    [ -n "$index" ] || continue
    picrophone_socket_dir_acl -a# "$index" "$dir" || return 1
  done < <(picrophone_socket_dir_acl_list "$dir" |
    awk -v want="user:$invoker" '$2 == want { sub(/:$/, "", $1); print $1 }' |
    sort -rn)
}

# picrophone_socket_dir_acl_apply DIR: makes DIR carry exactly the entries
# picrophone_socket_dir_acl_specs lists for the invoking user. A repeat run is
# a no-op rather than another pair of entries, so successive and concurrent
# sessions converge on the same grant instead of accumulating duplicates.
picrophone_socket_dir_acl_apply() {
  local dir="$1" invoker current spec
  invoker="$(id -un)"
  current="$(picrophone_socket_dir_acl_current "$dir" "$invoker")"
  if [ "$current" = "$(picrophone_socket_dir_acl_desired)" ]; then
    return 0
  fi
  if [ -n "$current" ]; then
    picrophone_socket_dir_acl_strip "$dir" "$invoker" || return 1
  fi
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    picrophone_socket_dir_acl +a "user:$invoker allow $spec" "$dir" || return 1
  done < <(picrophone_socket_dir_acl_specs)
}

# picrophone_socket_dir_acl_conflict DIR INVOKER: prints every allow entry
# that would give anyone other than 'pi' or INVOKER reach into DIR --
# traversal (list/search/execute), a write-ish grant, or inheritance into the
# children created there. A file_inherit entry applies to future children
# generally, so such an entry is refused rather than chmod'd: DIR has to stay
# a dedicated single-user directory for the grant above to mean what this
# launcher thinks it means.
picrophone_socket_dir_acl_conflict() {
  local dir="$1" invoker="$2" entry principal perms token
  local -a tokens=()
  while IFS= read -r entry; do
    principal="$(printf '%s\n' "$entry" | awk '{ print $2 }')"
    case "$principal" in
    "user:$invoker" | user:pi | owner) continue ;;
    esac
    case "$entry" in
    *" deny "*) continue ;;
    esac
    perms="$(printf '%s\n' "$entry" | awk '{ print $4 }')"
    tokens=()
    IFS=, read -r -a tokens <<<"$perms"
    for token in "${tokens[@]:-}"; do
      case "$token" in
      list | search | execute | write | append | add_file | add_subdirectory | \
        delete | delete_child | writeattr | writeextattr | \
        file_inherit | directory_inherit | only_inherit | inherit_only)
        printf '%s\n' "$entry"
        break
        ;;
      esac
    done
  done < <(picrophone_socket_dir_acl_list "$dir")
}

# prepare_picrophone_socket_dir DIR [VOICE]: creates DIR (pi-owned, mode 0700)
# and, when VOICE is 1 (this launch carries --voice), grants
# the invoking user the two ACL entries above. Every failure says what to do
# about it; a VOICE launch then returns non-zero so the caller refuses to
# start voice input on a socket Picrophone.app could never reach, while a
# non-voice launch keeps the older warn-and-continue behaviour and never
# touches DIR's ACLs at all -- so a session that needs no voice can neither
# add nor remove the entries a concurrent voice session depends on.
prepare_picrophone_socket_dir() {
  local dir="$1" voice="${2:-0}" conflict
  local prefix="warning" consequence=""
  if [ "$voice" = "1" ]; then
    prefix="error"
    consequence=" --voice was requested, so this launch stops here rather than start voice input on a socket Picrophone.app cannot reach."
  fi

  if [ -L "$dir" ]; then
    echo "$prefix: $dir is a symlink -- voice input needs a real pi-owned directory there, and following a symlink would put the socket somewhere this launcher never verified.$consequence" >&2
    [ "$voice" = "1" ] && return 1
    return 0
  fi
  if ! sudo -u pi mkdir -p "$dir"; then
    echo "$prefix: could not create $dir as 'pi' -- voice input will not work this session.$consequence" >&2
    [ "$voice" = "1" ] && return 1
    return 0
  fi
  if ! sudo -u pi test -O "$dir"; then
    echo "$prefix: $dir exists but is not owned by 'pi' -- leaving it alone; voice input will not work until it is removed.$consequence" >&2
    [ "$voice" = "1" ] && return 1
    return 0
  fi
  sudo -u pi chmod 700 "$dir"

  # Nothing below runs without the opt-in: a non-voice launch must leave the
  # ACLs exactly as another session left them.
  [ "$voice" = "1" ] || return 0

  conflict="$(picrophone_socket_dir_acl_conflict "$dir" "$(id -un)")"
  if [ -n "$conflict" ]; then
    echo "error: $dir carries ACL entries that reach it or the sockets inside it for someone other than 'pi' and you, so this launcher will not change anything there:" >&2
    echo "         $conflict" >&2
    echo "         Remove them (e.g. '/bin/chmod -a# <index> $dir') or delete the directory, then relaunch.$consequence" >&2
    return 1
  fi
  if ! picrophone_socket_dir_acl_apply "$dir"; then
    echo "error: could not grant you access to the socket $dir will hold (macOS '/bin/chmod +a' failed).$consequence" >&2
    return 1
  fi
}

seed_shared_auth_link() {
  local agent_dir="$1" shared="$FIXED_PI_HOME/auth.json"
  if sudo -u pi test -e "$agent_dir/auth.json" || sudo -u pi test -L "$agent_dir/auth.json"; then
    echo "==> note: $agent_dir/auth.json already exists -- leaving it as-is (no shared-auth symlink created)." >&2
    return 0
  fi
  if ! sudo -u pi test -e "$shared"; then
    sudo -u pi mkdir -p "$FIXED_PI_HOME"
    printf '{}\n' | sudo -u pi tee "$shared" >/dev/null
    sudo -u pi chmod 600 "$shared"
    echo "==> created the shared auth store $shared (pi-owned, mode 0600)." >&2
  fi
  sudo -u pi ln -s "$shared" "$agent_dir/auth.json"
  echo "==> linked $agent_dir/auth.json -> $shared (one OAuth store shared across profiles)." >&2
}

echo "==> Seeding $PROFILE_FLAG's agent dir $AGENT_DIR and this session's own transient state under $RUN_DIR (idempotent -- existing pi/session state is kept)..." >&2
SEED_DIRS=("$AGENT_DIR/extensions" "$AGENT_DIR/skills" "$STATE_DIR/sessions" "$NONO_STATE_DIR")
if [ "$PROFILE_FLAG" != "dm" ]; then
  SEED_DIRS+=("$GO_CACHE_DIR" "$GO_PATH_DIR" "$NIX_COMMAND_HOME")
fi
sudo -u pi mkdir -p "${SEED_DIRS[@]}"
# Both personas get the same bundle, so whichever one runs, picrophone needs
# its socket directory in place before nono starts -- macOS only, where
# picrophone exists at all and where the profiles grant the bind. This launch's
# own --voice state decides whether the invoking user's ACL
# entries are granted too; a voice launch that cannot get them refuses to
# start rather than open a `/voice` that could never connect.
if [ "$(uname -s)" = "Darwin" ]; then
  if ! prepare_picrophone_socket_dir "$PICROPHONE_SOCKET_DIR" "$VOICE_FLAG"; then
    exit 1
  fi
fi

# helm's own config/cache/data dirs (the HELM_* set_vars in BOTH base
# profiles -- see lib-common.sh's constants) plus, on a first launch, the
# repositories.yaml that gives helm a repository definition for every
# http(s) repo this repository's Chart.lock files name. Without it, `helm
# dependency build` (which agent-validate runs for every chart that
# declares dependencies) fails with "no repository definition for ..." for
# a chart whose subchart lives on a chart repo, e.g. the bjw-s library
# chart. Idempotent: an existing repositories.yaml is never rewritten.
# Persona-independent on purpose -- what breaks without it (helm deriving
# its config from the sandbox's $HOME) is a property of the sandbox, not
# of a profile, so there is no dm skip here.
helm_seed_repositories "$HELM_CHARTS_DIR"

# --- Live file sharing: grant, then record what was granted ---------------
# Every path in $SHARE_PATHS was already checked (share_path_check, see
# above) before any per-run state was even created. Granted in order
# (workdir first); if any grant fails partway through, everything
# granted so far this launch is released again (best-effort,
# interactive sudo allowed -- this launcher still has a controlling
# terminal at this point in both foreground and detached mode) before
# exiting non-zero, so a failed launch never leaves a half-shared
# workdir/extra behind.
echo "==> Live-sharing ${#SHARE_PATHS[@]} path(s) with 'pi': ${SHARE_PATHS[*]}" >&2
GRANTED_PATHS=()
for share_path in "${SHARE_PATHS[@]}"; do
  if ! share_grant "$share_path"; then
    echo "error: failed to live-share $share_path with 'pi' -- rolling back ${#GRANTED_PATHS[@]} already-granted path(s)." >&2
    for granted_path in "${GRANTED_PATHS[@]:-}"; do
      [ -n "$granted_path" ] || continue
      share_release "$granted_path" || true
    done
    exit 1
  fi
  GRANTED_PATHS+=("$share_path")
done
# Recorded AFTER every grant succeeds (merging -- deduping -- with
# whatever was already recorded for this run name, e.g. across a
# `--resume` relaunch), so a run's shared-paths file never lists a path
# that didn't actually get granted.
share_record_paths "$RUN_DIR" "${SHARE_PATHS[@]}"
share_write_workdir_path "$RUN_DIR" "$WORKDIR"
# The profile flag is recorded alongside the paths so sibling scripts that
# reuse this run's setup (shell.sh) resolve the SAME per-profile agent dir
# and make the same profile-specific decisions instead of assuming work
# (lib-common.sh's profile_flag_read falls back to "work" when absent).
profile_flag_write "$RUN_DIR" "$PROFILE_FLAG"

echo "    building pi-extra-extensions/pi-extra-skills..." >&2
EXTRA_EXT_PATH="$(nix build "$STACK_DIR#pi-extra-extensions" --no-link --print-out-paths)"
EXTRA_SKILLS_PATH="$(nix build "$STACK_DIR#pi-extra-skills" --no-link --print-out-paths)"
# Nix store paths are world-readable, so `pi` can read them directly --
# only the destination write needs to run as `pi`.
seed_bundle_as_pi "$EXTRA_EXT_PATH" "$AGENT_DIR/extensions"
seed_bundle_as_pi "$EXTRA_SKILLS_PATH" "$AGENT_DIR/skills"

echo "    layering $PROFILE_FLAG's config tree ($CONFIG_AGENT_DIR)..." >&2
tar_copy_to_pi "$CONFIG_AGENT_DIR" "$AGENT_DIR"
if [ -f "$CONFIG_WEB_SEARCH" ]; then
  sudo -u pi mkdir -p "$(dirname "$FIXED_WEB_SEARCH_FILE")"
  write_as_pi "$FIXED_WEB_SEARCH_FILE" "$CONFIG_WEB_SEARCH"
fi
# DM only: point this agent dir's auth.json at the one shared OAuth store
# (see seed_shared_auth_link above). Work keeps its own in-place auth.json.
if [ "$PROFILE_FLAG" = "dm" ]; then
  seed_shared_auth_link "$AGENT_DIR"
fi

EXTRA_GEN_ARGS=(--add "$FIXED_PI_HOME" --add "/tmp")
if [ "$PROFILE_FLAG" != "dm" ]; then
  EXTRA_GEN_ARGS+=(--add "$GO_CACHE_DIR")
fi
while IFS= read -r shell_env_path; do
  [ -n "$shell_env_path" ] || continue
  EXTRA_GEN_ARGS+=(--add "$shell_env_path")
done < <(resolve_shell_env_grants | awk '!seen[$0]++')
for add_path in "${ADD_PATHS[@]:-}"; do
  [ -n "$add_path" ] || continue
  EXTRA_GEN_ARGS+=(--add "$add_path")
done
for clone_path in "${CLONE_PATHS[@]:-}"; do
  [ -n "$clone_path" ] || continue
  EXTRA_GEN_ARGS+=(--add "$clone_path")
done
# Secret NAMES (never values) -- see ALLOW_VAR_ARGS's own comment above.
# Guarded on a non-empty array so an empty launch never slips a stray empty
# argument into gen-profile.sh's argv.
if [ "${#ALLOW_VAR_ARGS[@]}" -gt 0 ]; then
  EXTRA_GEN_ARGS+=("${ALLOW_VAR_ARGS[@]}")
fi

if [ "$DETACHED_FLAG" != "1" ]; then
  # --- Foreground mode: approval helper and nono share this process's
  # lifetime. ---------------------------------------------------------
  INFO_FILE="$(mktemp -u)"
  HELPER_PID=""
  VOICE_HELPER_PID=""
  VOICE_INFO_FILE=""
  VOICE_GEN_ARGS=()
  # shellcheck disable=SC2329 # invoked indirectly via `trap ... EXIT` below
  stop_helper() {
    if [ -n "$HELPER_PID" ] && kill -0 "$HELPER_PID" 2>/dev/null; then
      kill "$HELPER_PID" 2>/dev/null || true
    fi
    if [ -n "$VOICE_HELPER_PID" ] && kill -0 "$VOICE_HELPER_PID" 2>/dev/null; then
      kill "$VOICE_HELPER_PID" 2>/dev/null || true
    fi
    rm -f "$INFO_FILE"
    if [ -n "$VOICE_INFO_FILE" ]; then
      rm -f "$VOICE_INFO_FILE"
    fi
    local shared_path
    while IFS= read -r shared_path; do
      [ -n "$shared_path" ] || continue
      share_release "$shared_path" --self-run "$SESSION_NAME" || echo "warning: failed to release live share of $shared_path -- run 'nix run .#stop -- $SESSION_NAME' to finish restoring ownership/ACLs." >&2
    done < <(share_read_paths "$RUN_DIR")
  }
  trap stop_helper EXIT

  # --- Voice: the host-side launch helper (macOS, --voice only) ---------
  # Picrophone.app cannot be started from inside the sandbox, so the helper
  # runs as the invoking user on a private per-session socket, and the
  # generated profile gets connect access to exactly that socket. Its token
  # reaches `pi` through the environment only -- never argv, never a log.
  if [ "$VOICE_FLAG" = "1" ]; then
    VOICE_LAUNCH_HELPER_BIN="$(resolve_stack_bin PI_STACK_VOICE_LAUNCH_HELPER_BIN voice-launch-helper)"
    VOICE_APP_BUNDLE="$EXTRA_EXT_PATH/node_modules/picrophone-darwin/bin/Picrophone.app"
    VOICE_INFO_FILE="$(mktemp -u)"
    "$VOICE_LAUNCH_HELPER_BIN" --info-file "$VOICE_INFO_FILE" --parent-pid "$$" \
      --app "$VOICE_APP_BUNDLE" --stt-dir "$PICROPHONE_SOCKET_DIR" &
    VOICE_HELPER_PID=$!
    for _ in $(seq 1 50); do
      [ -s "$VOICE_INFO_FILE" ] && break
      if ! kill -0 "$VOICE_HELPER_PID" 2>/dev/null; then
        echo "error: voice launch helper (pid $VOICE_HELPER_PID) exited before writing its startup info file -- see its stderr output above for why. --voice needs the pinned Picrophone.app in $EXTRA_EXT_PATH and a pi-owned $PICROPHONE_SOCKET_DIR." >&2
        exit 1
      fi
      sleep 0.1
    done
    if [ ! -s "$VOICE_INFO_FILE" ]; then
      echo "error: voice launch helper never wrote its startup info file -- check its stderr output above." >&2
      exit 1
    fi
    PI_VOICE_LAUNCH_SOCKET="$("$JQ_BIN" -r .socket "$VOICE_INFO_FILE")"
    PI_VOICE_LAUNCH_TOKEN="$("$JQ_BIN" -r .token "$VOICE_INFO_FILE")"
    if [ -z "$PI_VOICE_LAUNCH_SOCKET" ] || [ -z "$PI_VOICE_LAUNCH_TOKEN" ]; then
      echo "error: the voice launch helper's info file carries no socket or token." >&2
      exit 1
    fi
    export PI_VOICE_LAUNCH_SOCKET PI_VOICE_LAUNCH_TOKEN
    PRESERVE_LIST="$PRESERVE_LIST,PI_VOICE_LAUNCH_SOCKET,PI_VOICE_LAUNCH_TOKEN"
    VOICE_GEN_ARGS=(--unix-socket "$PI_VOICE_LAUNCH_SOCKET")
    echo "==> Voice: Picrophone.app launches through $PI_VOICE_LAUNCH_SOCKET (helper pid $VOICE_HELPER_PID, app $VOICE_APP_BUNDLE)." >&2
  fi

  "$APPROVAL_HELPER_BIN" --ui auto --info-file "$INFO_FILE" --parent-pid "$$" &
  HELPER_PID=$!
  for _ in $(seq 1 50); do
    [ -s "$INFO_FILE" ] && break
    # The helper now fails loudly (non-zero exit, no silent deny-all
    # fallback) when `--ui auto` can't find a usable prompter -- most
    # commonly over SSH with no tmux session to talk to. Detect that exit
    # immediately instead of waiting out the whole poll loop first.
    if ! kill -0 "$HELPER_PID" 2>/dev/null; then
      echo "error: approval helper (pid $HELPER_PID) exited before writing its startup info file -- see its stderr output above for why. Over SSH/headless, it requires tmux: start tmux first (e.g. 'tmux new -s pi'), then run this command from inside that tmux session (so \$TMUX is set)." >&2
      exit 1
    fi
    sleep 0.1
  done
  if [ ! -s "$INFO_FILE" ]; then
    echo "error: approval helper never wrote its startup info file -- check its stderr output above." >&2
    exit 1
  fi
  WEBHOOK_URL="$("$JQ_BIN" -r .url "$INFO_FILE")"

  echo "==> Generating the nono profile..." >&2
  TMP_PROFILE="$(mktemp)"
  # $FIXED_PI_HOME, /tmp, and every resolved shell-environment grant are
  # already in EXTRA_GEN_ARGS, above -- shared with the --detached branch
  # further down, nothing hardcoded or foreground-only left here.
  "$GEN_PROFILE_SH" --base "$BASE_PROFILE" --out "$TMP_PROFILE" \
    --webhook-url "$WEBHOOK_URL" --workdir "$WORKDIR" --state-dir "$STATE_DIR" \
    "${EXTRA_GEN_ARGS[@]}" "${READ_ROOT_ARGS[@]}" "${EXEC_DIR_ARGS[@]}" "${VOICE_GEN_ARGS[@]}"
  write_as_pi "$RUN_DIR/profile.json" "$TMP_PROFILE"
  rm -f "$TMP_PROFILE"

  export PI_CODING_AGENT_DIR="$AGENT_DIR"
  export XDG_STATE_HOME="$NONO_STATE_DIR"
  export SSL_CERT_FILE="$CA_BUNDLE"
  export NIX_SSL_CERT_FILE="$CA_BUNDLE"
  export NODE_EXTRA_CA_CERTS="$CA_BUNDLE"
  # Work only -- see the PRESERVE_LIST comment above.
  if [ "$PROFILE_FLAG" != "dm" ]; then
    export GOCACHE="$GO_CACHE_DIR"
    export GOPATH="$GO_PATH_DIR"
  fi

  NONO_ARGS=(run --profile "$RUN_DIR/profile.json" --allow-cwd)
  [ "$AUDIT_FLAG" = "1" ] && NONO_ARGS+=(--audit-integrity)
  NONO_ARGS+=(--name "$SESSION_NAME" --)
  PAYLOAD_ARGS=(sh -c "export HOME=\"$PI_USER_HOME\"; exec \"\$@\"" sh "$PI_BIN")
  [ "$RESUME_FLAG" = "1" ] && PAYLOAD_ARGS+=(--resume)

  echo "==> Starting nono as 'pi' (session: $SESSION_NAME, nono HOME: $HOME, payload HOME: $PI_USER_HOME)..." >&2
  # The outer wrapper deliberately does NOT touch HOME: `sudo -u pi` does
  # not reset $HOME on its own, so nono inherits whatever HOME this
  # launcher has (the invoking user's -- host-side code above still needs
  # it, and nono's own protected roots must stay where they already are).
  # Only the payload's HOME is rewritten, inside PAYLOAD_ARGS above.
  sudo -u pi --preserve-env="$PRESERVE_LIST" -- \
    sh -c "cd \"\$1\"; shift; export PATH=\"${EXTRA_PATH:+$EXTRA_PATH:}\$PATH\"; exec \"\$@\"" sh "$WORKDIR" \
    "$NONO_BIN" "${NONO_ARGS[@]}" "${PAYLOAD_ARGS[@]}"
  exit $?
fi

sudo -v

# --- 1. supervisor.sh (pi-owned, runs as `pi`) -------------------------
SUPERVISOR_SCRIPT="$RUN_DIR/supervisor.sh"
TMP_SUPERVISOR="$(mktemp)"
GEN_ARGS_QUOTED="$(printf '%q ' "${EXTRA_GEN_ARGS[@]}" "${READ_ROOT_ARGS[@]}" "${EXEC_DIR_ARGS[@]}")"
# Precomputed as plain strings (rather than inline conditionals inside the
# heredoc below) so the generated script never needs a conditional
# line-continuation -- much easier to get right than juggling printf/
# backslash escaping inside an already-escaped heredoc.
NONO_RUN_EXTRA_FLAGS=""
[ "$AUDIT_FLAG" = "1" ] && NONO_RUN_EXTRA_FLAGS=" --audit-integrity"
PI_RESUME_SUFFIX=""
[ "$RESUME_FLAG" = "1" ] && PI_RESUME_SUFFIX=" --resume"
# GO_ENV_EXPORTS: the Go toolchain env lines for the generated supervisor,
# empty under --profile dm (which declares no Go toolchain at all -- same
# work-only condition as this script's own foreground exports above), so
# both modes stay consistent.
GO_ENV_EXPORTS=""
if [ "$PROFILE_FLAG" != "dm" ]; then
  GO_ENV_EXPORTS="export GOCACHE=\"$GO_CACHE_DIR\"
export GOPATH=\"$GO_PATH_DIR\""
fi
cat >"$TMP_SUPERVISOR" <<SUPERVISOR
#!/usr/bin/env bash
set -uo pipefail
WEBHOOK_URL="\${1:?supervisor.sh requires the approval webhook URL as its one argument -- started by wrapper.sh, see start-agent.sh}"

TMP_PROFILE="\$(mktemp)"
"$GEN_PROFILE_SH" --base "$BASE_PROFILE" --out "\$TMP_PROFILE" \\
  --webhook-url "\$WEBHOOK_URL" --workdir "$WORKDIR" --state-dir "$STATE_DIR" \\
  $GEN_ARGS_QUOTED
cp "\$TMP_PROFILE" "$RUN_DIR/profile.json"
rm -f "\$TMP_PROFILE"

# NOTE: HOME is deliberately NOT assigned here (unlike
# PI_CODING_AGENT_DIR/XDG_STATE_HOME/... below). This nono process must
# keep inheriting the invoking user's HOME, because nono protects BOTH
# its legacy \$HOME/.nono root and its current \$XDG_STATE_HOME/nono root:
# exporting HOME="$PI_USER_HOME" here would create the legacy protected
# root /var/lib/pi/.nono (/private/var/lib/pi/.nono on macOS), which
# overlaps system_read_macos' /private/var grant and makes nono refuse to
# initialize. The payload wrapper on the nono command below assigns
# HOME="$PI_USER_HOME" to the pi process itself only -- see
# IMPLEMENTERS.md's "Sandbox HOME and the Go toolchain env" section.
export PATH="${EXTRA_PATH:+$EXTRA_PATH:}\$PATH"
export PI_CODING_AGENT_DIR="$AGENT_DIR"
export XDG_STATE_HOME="$NONO_STATE_DIR"
export SSL_CERT_FILE="$CA_BUNDLE"
export NIX_SSL_CERT_FILE="$CA_BUNDLE"
export NODE_EXTRA_CA_CERTS="$CA_BUNDLE"
$GO_ENV_EXPORTS
cd "$WORKDIR"
"$NONO_BIN" run --profile "$RUN_DIR/profile.json" --allow-cwd$NONO_RUN_EXTRA_FLAGS --detached --name "$SESSION_NAME" -- \
  sh -c 'export HOME="$PI_USER_HOME"; exec "\$@"' sh "$PI_BIN"$PI_RESUME_SUFFIX

while "$NONO_BIN" ps 2>/dev/null | grep -q "$SESSION_NAME"; do
  sleep 5
done
SUPERVISOR
write_as_pi "$SUPERVISOR_SCRIPT" "$TMP_SUPERVISOR"
sudo -u pi chmod +x "$SUPERVISOR_SCRIPT"
rm -f "$TMP_SUPERVISOR"

# --- 2. wrapper.sh (invoking-user-owned, runs as the invoking user) ----
# HELPER_STATE_DIR: a fresh, invoking-user-owned, invoking-user-writable
# scratch dir for the helper's --info-file (contains the bearer token --
# removed again once the helper is stopped). Deliberately NOT under
# $RUN_DIR (pi-owned, not writable by the invoking user).
HELPER_STATE_DIR="$(mktemp -d "${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/pi-sandbox-helper.XXXXXX")"
HELPER_INFO_FILE="$HELPER_STATE_DIR/approval-helper-info.json"
WRAPPER_FAIL_MARKER="$HELPER_STATE_DIR/wrapper.failed"
# WRAPPER_LOG lives OUTSIDE HELPER_STATE_DIR (which gets rm -rf'd by the
# wrapper once the helper is stopped) so it survives for the user to
# inspect after the detached session ends.
WRAPPER_LOG="$(mktemp --suffix=.log "${TMPDIR:-/tmp}/pi-sandbox-wrapper-$SESSION_NAME.XXXXXX")"
WRAPPER_SCRIPT="$HELPER_STATE_DIR/wrapper.sh"

cat >"$WRAPPER_SCRIPT" <<WRAPPER
#!/usr/bin/env bash
set -uo pipefail
"$APPROVAL_HELPER_BIN" --ui auto --info-file "$HELPER_INFO_FILE" --parent-pid "\$\$" &
HELPER_PID=\$!
for _ in \$(seq 1 50); do
  [ -s "$HELPER_INFO_FILE" ] && break
  if ! kill -0 "\$HELPER_PID" 2>/dev/null; then
    echo "approval helper exited before writing its startup info file -- see the lines above for why (over SSH/headless, it requires tmux: start tmux first, then run start-agent.sh from inside that session so \\\$TMUX is set)." >&2
    touch "$WRAPPER_FAIL_MARKER"
    exit 1
  fi
  sleep 0.1
done
if [ ! -s "$HELPER_INFO_FILE" ]; then
  echo "approval helper never wrote its startup info file within the timeout." >&2
  kill "\$HELPER_PID" 2>/dev/null || true
  touch "$WRAPPER_FAIL_MARKER"
  exit 1
fi
WEBHOOK_URL="\$("$JQ_BIN" -r .url "$HELPER_INFO_FILE")"

# The supervisor.log redirect must happen INSIDE the sudo'd process (as
# \`pi\`): the invoking user (this wrapper) has no write access into
# \$RUN_DIR to open that file itself before exec'ing sudo.
sudo -u pi --preserve-env="$PRESERVE_LIST" -- \\
  bash -c 'exec bash "\$1" "\$2" >"\$3" 2>&1 </dev/null' bash \\
  "$SUPERVISOR_SCRIPT" "\$WEBHOOK_URL" "$RUN_DIR/supervisor.log"

# Release every live-shared path recorded for this run, now that the
# supervisor (and so the nono session it started) has exited --
# --noninteractive, since this wrapper has no controlling terminal to
# prompt on at this point (it was started via setsid, detached from the
# launcher). A failure here is logged to this wrapper's own log (not
# fatal to the wrapper itself) and points at \`nix run .#stop\` to finish
# the job.
export PERSONAL_MONOREPO_LOCATION="$PERSONAL_MONOREPO_LOCATION"
# shellcheck source=lib-common.sh
# shellcheck disable=SC1091
source "$STACK_DIR/scripts/lib-common.sh"
while IFS= read -r shared_path; do
  [ -n "\$shared_path" ] || continue
  share_release "\$shared_path" --self-run "$SESSION_NAME" --noninteractive || echo "warning: failed to release live share of \$shared_path -- run 'nix run .#stop -- $SESSION_NAME' to finish restoring ownership/ACLs." >&2
done < <(share_read_paths "$RUN_DIR")

kill "\$HELPER_PID" 2>/dev/null || true
rm -rf "$HELPER_STATE_DIR"
WRAPPER
chmod +x "$WRAPPER_SCRIPT"

# --- 3. Launch the wrapper, detached, and verify the helper came up
# before this launcher itself returns -----------------------------------
echo "==> --detached: starting the approval helper as you (logs: $WRAPPER_LOG) and a supervisor as 'pi' (logs: $RUN_DIR/supervisor.log)..." >&2
setsid bash "$WRAPPER_SCRIPT" >>"$WRAPPER_LOG" 2>&1 </dev/null &
WRAPPER_PID=$!
disown

for _ in $(seq 1 50); do
  [ -s "$HELPER_INFO_FILE" ] && break
  if [ -e "$WRAPPER_FAIL_MARKER" ] || ! kill -0 "$WRAPPER_PID" 2>/dev/null; then
    echo "error: approval helper failed to start for the detached session -- see $WRAPPER_LOG for its stderr output. Over SSH/headless, it requires tmux: start tmux first (e.g. 'tmux new -s pi'), then run start-agent.sh from inside that tmux session (so \$TMUX is set)." >&2
    exit 1
  fi
  sleep 0.1
done
if [ ! -s "$HELPER_INFO_FILE" ]; then
  echo "error: approval helper never wrote its startup info file within the timeout -- see $WRAPPER_LOG." >&2
  exit 1
fi

echo "==> Detached session '$SESSION_NAME' starting (supervisor: $RUN_DIR/supervisor.log, approval helper: $WRAPPER_LOG). Use the ps/attach/stop wrappers to interact with it." >&2
