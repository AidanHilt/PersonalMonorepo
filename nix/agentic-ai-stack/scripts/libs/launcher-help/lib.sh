# shellcheck disable=SC2329
print_help() {
  cat <<'EOF'
Usage: start-agent.sh [FLAGS]

Starts one nono-sandboxed `pi` session as the untrusted `pi` user (nix run
.#start-agent). See IMPLEMENTERS.md's "Launcher and approval helper"
section for the full architecture writeup.

Flags:
  --profile <persona>        Which persona to launch: its flake-owned nono
                             profile (personas/<name>/profile.base.json),
                             its pi agent config tree
                             (personas/<name>/agent/), its launcher runtime
                             settings (personas/<name>/runtime.json), its
                             launch settings (personas/<name>/launch.json)
                             and so its agent dir, network, command policy,
                             default flags, default workdir and secrets.
                             Default "work": coding sessions against the
                             monorepo, with the Nix daemon,
                             GitHub/Go/exa egress and the mediated `nix`
                             command. "dm": a Pathfinder 2e planning
                             assistant, whose workdir is a campaign
                             folder, with NO Nix access (no daemon
                             socket, no mediated `nix`, no Go toolchain
                             env) and only the PF2 reference sites
                             allow-listed. The personas keep
                             completely separate PI_CODING_AGENT_DIRs
                             (see "Idempotent per-run seeding" below);
                             one whose settings say "auth": "shared"
                             shares one auth.json, and all of them share
                             one extensions/skills bundle.
                             A persona directory is DISCOVERED, not
                             listed here: any directory holding
                             profile.base.json and agent/ launches, and
                             what it prepares for the payload comes from
                             its own runtime.json (gitIdentity, go,
                             mediatedNix, auth -- minimal defaults when
                             the file is absent), never from its name.
                             An unknown name is an error naming the
                             personas that were found; unusable runtime
                             settings are an error naming the file and
                             the field -- see personas/README.md.
  --workdir PATH             Use PATH as this session's live-shared
                             workdir (nono's own "workdir") instead of
                             the invoking shell's current directory. Goes
                             through exactly the same share_path_check
                             gate as `$(pwd)` does, and is never created
                             -- it has to exist. Overrides any workdir the
                             persona's launch settings configure (dm's
                             campaign folder), which is used only when no
                             --workdir is given.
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
                             "pi". NOTE: this persona's own shared
                             PI_CODING_AGENT_DIR
                             (/var/lib/pi/.pi/agent-<persona> --
                             agent-work for work, agent-dm for dm --
                             see "Idempotent per-run seeding / --resume"
                             below) is what
                             actually makes `--resume` meaningful now --
                             it is the SAME directory for every --name of
                             that persona,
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
  PI_STACK_INSTANCE            The stack instance this app was built from
                                (its own source tree), set automatically by
                                flake.nix's app wrapper; personas/,
                                gen-profile.sh, lib-common.sh and the bundle
                                builds resolve from it, never from a stack
                                directory's name. Only needed by hand when
                                running a script directly.
  PI_STACK_NONO_BIN, PI_STACK_PI_BIN, PI_STACK_JQ_BIN,
  PI_STACK_APPROVAL_HELPER_BIN, PI_STACK_VOICE_LAUNCH_HELPER_BIN,
  PI_STACK_CAT_BIN, PI_STACK_KEEPASS_RETRIEVE_SECRET_BIN
                               Absolute store paths for nono/pi/jq/the
                               approval helper/the voice launch helper/the
                               `cat` and `keepass-retrieve-secret`
                               executables a persona's launch settings may
                               run, set automatically by flake.nix's
                               apps.start-agent wrapper (this
                               flake provisions nono+pi itself, from
                               nixpkgs-unstable, and reads the two launch
                               executables from its `scripts` input). Only
                               needed manually if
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

Persona launch settings (personas/<name>/launch.json):
  A persona may carry its own launch settings, and this launcher applies them to
  every launch of that persona -- the host wrapper in nix/scripts is a pure
  delegation to this app, so a direct `nix run .#start-agent` and the wrapper
  get exactly the same ones. An absent file means no defaults at all. Schema
  and semantics: personas/README.md. In short:

  - flags:      default arguments, parsed BEFORE your own, so a flag you pass
                wins (a caller --name replaces a configured one; repeatable
                --add/--clone keep the configured entries first, then yours).
                Only --add, --clone, --secret, --name, --audit, --voice,
                --detached, --resume and --dry-run may appear there -- never
                --profile or --workdir. Values are argv tokens, never shell
                code: exactly ${HOME}, ${PERSONAL_MONOREPO_LOCATION} and
                ${PI_SANDBOX__KUBECONFIG_DIR} are expanded, and any other
                placeholder-shaped text is refused. ${PI_SANDBOX__KUBECONFIG_DIR}
                falls back to $HOME/.config/pi-sandbox/kubeconfigs when it is
                unset or empty, exactly as gen-kubeconfig's own default does.
  - workdir:    a default workdir, created only when the file asks for it and
                only when you gave no --workdir (see --workdir above).
  - secrets:    each entry names an environment variable, one of exactly two
                sources (`keepass` through the keepass-retrieve-secret helper,
                or `cat` on a host file) and its explicit arguments. The value
                is injected exactly like --secret (environment only, never
                argv), and a --secret NAME=VALUE of your own skips the
                configured retrieval for that NAME entirely. A helper's own
                stderr goes to a private mode-0600 file under /tmp
                (start-agent-secret-<NAME>-XXXXXX), kept after success and
                after failure alike and never printed, so a diagnosis is still
                there afterwards; those files may hold sensitive host detail,
                so delete them when you no longer need them. A failed or EMPTY
                retrieval aborts the launch, naming the secret.

Live file sharing (workdir, --add, --clone):  Your current working directory (nono's own "workdir") -- or --workdir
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
  your global git config is not readable there. A persona whose
  runtime.json sets "gitIdentity": "optional" (the default, and dm's
  setting) treats that author-identity lookup as best-effort only (a
  campaign folder is not a git repository): a missing identity warns and
  the launch continues.

Idempotent per-run seeding / --resume:
  Every launch re-syncs THIS PERSONA's own persistent agent dir --
  /var/lib/pi/.pi/agent-<persona> (agent-work for work, agent-dm for dm) --
  (PI_CODING_AGENT_DIR, the same directory for every --name of that
  persona) from personas/<persona>/agent/, plus the
  pi-extra-extensions/pi-extra-skills build
  outputs -- but it only ever ADDS/overwrites those specific files, never
  deletes that directory first. So anything `pi` itself persists there
  (its own session history, included) survives across EVERY launch of
  that persona,
  whatever --name is given -- that's what makes --resume meaningful.
  The personas never share an agent dir (one persona's tree is not
  touched by another's launch), they share one extensions/skills bundle,
  and a persona whose runtime.json sets "auth": "shared" gets its
  auth.json linked to /var/lib/pi/.pi/auth.json (see IMPLEMENTERS.md); a
  persona with "auth": "local" keeps its own credentials untouched.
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

The approval helper's diagnostics (its stderr) go to a per-launch log file
(mode 0600, invoking-user-owned; the path is printed at startup and named
in every startup-failure message). Its STDOUT carries the startup JSON,
bearer token included, so it is discarded outright and never logged. The
same log collects the voice launch helper's diagnostics under --voice.

See README.md and IMPLEMENTERS.md for the full writeup.
EOF
}
