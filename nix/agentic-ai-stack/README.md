# Pi Sandbox Stack (nono)

A Nix-built sandbox for running the [Pi coding agent](https://github.com/earendil-works/pi)
against real projects, isolated by [nono](https://github.com/nolabs-ai/nono)
(Landlock on Linux, Seatbelt on macOS) rather than a container boundary. See
[IMPLEMENTERS.md](IMPLEMENTERS.md) for the design rationale and threat
model; this README is the practical "how do I run it" summary.

## Layout

```
flake.nix               # packages: nono, pi-coding-agent, pi-extra-extensions,
                         # pi-extra-skills, approval-helper; apps: start-agent,
                         # attach, ps, stop, shell, gen-kubeconfig,
                         # update-pi-extensions
approval-helper/         # host-side Go process implementing nono's webhook
                         # approval protocol (see "Approvals" below)
personas/                # one directory per persona, plus the shared one
  README.md              # the convention: what makes a directory a persona
  shared/
    common.base.json     # flake-owned shared base every persona extends
    web-search.json      # shared by every persona
  work/
    profile.base.json    # flake-owned base nono profile: coding sessions
    runtime.json         # launcher runtime settings: git identity, Go,
                         # mediated nix, shared/local auth (see personas/README.md)
    agent/               # that persona's pi agent config tree (1:1 mirror
                         # of PI_CODING_AGENT_DIR, layered at launch)
  dm/
    profile.base.json    # flake-owned base nono profile: DM/PF2e persona
    runtime.json
    agent/
scripts/
  start-agent.sh, attach.sh, ps.sh, stop.sh, shell.sh
                         # assembled at build time: their `#include` lines are
                         # resolved against libs/ (see flake.nix's mkStackApp),
                         # so run them through `nix run .#<app>`
  libs/<subject>/lib.sh  # the shared shell libraries, one directory per
                         # subject: stack-paths, personas, agent-dirs,
                         # session, share, session-bookkeeping, git-env,
                         # helm-repos, pi-writes, picrophone-socket,
                         # launcher-*
  lib-common.sh          # source-side aggregator for the standalone harnesses
                         # (sources libs/ in dependency order; not used by the
                         # shipped apps)
  gen-profile.sh         # composes a launch-ready profile from a base +
                         #   per-launch filesystem grants
  gen-kubeconfig.sh      # generates an RBAC-scoped kubeconfig
  update-pi-extensions.sh
extensions/, extra-extensions.nix   # pre-built npm/git extensions pipeline
                         # (one bundle, laid into every persona's agent dir)
extra-skills.nix          # build-time pinned agent skills bundle (same)
```

## Personas: work, DM, and any you add

This stack runs personas as separate **configurations** on top of one shared
runtime — same flake, same `pi`/`nono` builds, same extension/skill bundle, one
optional shared `auth.json` — and each has its own nono persona profile, its
own agent config tree, its own
persistent agent dir under `/var/lib/pi/.pi/`, and its own launcher runtime
settings. All four of those live in
one directory per persona under `personas/` (see
[personas/README.md](personas/README.md)). Two ship today: `work` (the coding
persona, the default) and `dm` (Pathfinder 2e planning).

A persona directory is DISCOVERED from `personas/`, never listed: `--profile
<name>` derives the profile file, the config tree, the agent dir and the
settings from the name. Every valid persona launches, and a broken one fails
the launch outright rather than being skipped. Nothing about a persona's
behaviour is inferred from its name — what differs is its
`personas/<name>/runtime.json`, whose four fields default to the minimal
setup (a missing git identity only warns, no Go toolchain, no mediated `nix`,
shared auth):

```json
{
  "gitIdentity": "required",
  "go": true,
  "mediatedNix": true,
  "auth": "local"
}
```

See [personas/README.md](personas/README.md) for the field table, the defaults
and the validation rules (an unknown field or a bad value fails the launch,
never silently falls back).

| | work | DM |
|---|---|---|
| launcher (`nix/scripts`) | `start-agent` | `start-agent --profile dm` |
| `start-agent.sh --profile` | `work` (default) | `dm` |
| base nono profile | `personas/work/profile.base.json` | `personas/dm/profile.base.json` |
| runtime settings | `personas/work/runtime.json` | `personas/dm/runtime.json` |
| launch settings | `personas/work/launch.json` | `personas/dm/launch.json` |
| shared base (every persona) | `personas/shared/common.base.json`, resolved as `pi-sandbox-common` | same |
| agent config tree | `personas/work/agent/` | `personas/dm/agent/` |
| agent dir (`PI_CODING_AGENT_DIR`) | `/var/lib/pi/.pi/agent-work/` | `/var/lib/pi/.pi/agent-dm/` |
| git author identity | required (the launch aborts without one) | optional (only warns) |
| OAuth store | its own `auth.json` (`"auth": "local"`) | the shared store (`"auth": "shared"`) |
| workdir | your cwd (a repo checkout) | a campaign folder |
| Nix daemon / mediated `nix` | yes | **no** |
| Go toolchain env (`GOCACHE`/`GOPATH`) | yes | **no** |
| helm config/cache (`HELM_*`) | `/tmp/pi-helm`, seeded from this repo's `Chart.lock` files | same — see "Helm in the sandbox" (persona-independent) |
| Kubernetes API `open_port` | 6443 | **none** |
| allow-listed egress | the shared list (Ollama Cloud, exa.ai, `auth.openai.com`, helm chart repos, LAN) plus GitHub, Go proxy, Nix caches | the shared list plus `aonprd.com`, `2e.aonprd.com`, `paizo.com` |

> **Upgrading an existing installation**: the persistent agent dir is now
> derived uniformly as `agent-<persona>`, so work's is
> `/var/lib/pi/.pi/agent-work` rather than the pre-hierarchy
> `/var/lib/pi/.pi/agent`. A host that has run an older version holds its state
> in `agent/`, and this stack carries no migration logic of its own: make the
> two names refer to the same data ONCE, by hand, BEFORE the first launch of
> this version, with `nix/scripts`' host-side command:
>
> ```sh
> nono ps                                 # whatever it lists is still running
> nono stop <name>                        # each name, until `nono ps` is empty
> agent-migrate-persona-state --dry-run   # report the decision, change nothing
> agent-migrate-persona-state             # create the link
> ```
>
> It creates exactly one symlink, `/var/lib/pi/.pi/agent-work -> agent`, and
> only after checking that no session is live, that `agent/` is a real
> `pi`-owned directory and that `agent-work` holds nothing at all. Nothing is
> moved, copied, merged, overwritten or deleted, and pi's own files —
> `auth.json` included — are neither read nor modified; running it again
> reports `already migrated`. A host that never ran this stack needs no step
> at all, and a fresh installation creates no link. There is no legacy alias in
> the launcher either — it only ever names the standard path, so a launch that
> cannot find `agent-work/` starts a fresh directory, exactly as a first-time
> install does. See `nix/scripts/README.md` for what the command refuses.

The two persona files carry only their own reach: both `extends` one
shared base by name (`pi-sandbox-common`, i.e. the repo file
`personas/shared/common.base.json`). Whatever the
two personas have in common — the runtime groups, `signal_mode`/
`capability_elevation`, the read-write workdir, `/tmp` and the macOS-gated
`/tmp/picrophone` bind, the model/search/LAN/chart-repository egress, the
rollback exclusions, the shared `environment.allow_vars` list, the
`HELM_*` `set_vars` and the six deny-only system commands — lives there,
so a grant added to it widens BOTH personas. Persona-specific reach (the
Nix daemon socket, the mediated `nix` command, `open_port: [6443]`,
`git_config`, the Go env and the GitHub/Go/Nix-cache hosts for work; the
PF2 sites for DM) stays in the persona's own file.

`extends` resolves by NAME, not path: nono looks for a sibling
`<name>.json` next to the profile file it was given. The file `nono run`
reads is the generated launch profile under
`/tmp/pi-sessions/<name>-<timestamp>/`, so `start-agent.sh` installs
`personas/shared/common.base.json` beside it as `pi-sandbox-common.json` on every
launch — foreground and `--detached` alike — and `shell.sh` does the same
if a run somehow has none. Running `nono profile show` on a bare repo
profile therefore fails with "base profile 'pi-sandbox-common' not found";
put the base beside it first. The design rationale and the merge rules it
relies on are in IMPLEMENTERS.md's "How nono resolves the shared base".

The work persona is unchanged: coding sessions in the monorepo, with the Nix
daemon, the mediated `nix` command, GitHub/Go egress and the plan/dispatch/
validate workflow. The DM persona is a Pathfinder 2e planning assistant: its
workdir is a **campaign folder** (markdown notes, encounters, stat blocks)
where it may create and organize files, its rules answers come from its own
PF2 knowledge refreshed against the Archives of Nethys (`aonprd.com`,
`2e.aonprd.com`) or Paizo (`paizo.com`), and it has no build tooling at all
— no daemon socket, no mediated `nix`, no Go env, no cluster access. (The
`HELM_*` env row above is not build tooling for that persona: it fixes
helm's config location in the sandbox, and the shared base carries it
because the sandbox `HOME` it derives from is the same for both — see
"Helm in the sandbox" below.)

The flake's checks resolve BOTH personas the way a launch does (base
installed beside the generated profile) and assert the resulting policy
with `nono profile show --json`: `work-profile` and `dm-profile` pin each
persona's effective permissions, and `profile-inheritance` pins the split
itself — that the shared base stays persona-neutral and that the DM
persona's resolved profile never gains anything the work persona lacks.
`nix build .#checks.<system>.agent-validate` runs them all (see
IMPLEMENTERS.md's "Checks" for the full list).

```sh
start-agent --profile dm   # campaign folder: ~/Documents/Campaigns, created if missing
start-agent --profile dm --workdir ~/Documents/RiseOfTheRunelords
```

The launcher applies the persona's own launch defaults from its `launch.json`
(see [personas/README.md](personas/README.md)) — default launcher arguments,
the campaign workdir for DM (created when missing; a caller `--workdir`
overrides it and is never created) — and retrieves the configured secrets into
the session's environment. The `nix/scripts` `start-agent` host wrapper is a
thin delegation to `nix run .#start-agent`, so a direct launch and the wrapper
get exactly the same defaults. Every other flag is passed through (e.g.
`--dry-run`, `--detached`, `--add`). `start-agent.sh` itself takes
`--profile work|dm` plus an optional **`--workdir PATH`** that replaces the
invoking shell's `$PWD` as the session's live-shared workdir. See
the "Idempotent per-run seeding / --resume" note below for how the two
agent dirs relate to each other.

## Models and providers

The work persona starts on a router virtual model, `codex-failover/auto`
(`personas/work/agent/settings.json`), backed by ChatGPT Plus through Pi's
own `openai-codex` provider. The DM persona keeps
`ollama-cloud/glm-5.3-flash`.

`personas/work/agent/extensions/codex-failover-router/` registers that virtual
model (auto-discovered from the agent dir's `extensions/`) and routes
each turn to `openai-codex/gpt-6.1-terra`, falling back to
`ollama-cloud/glm-5.3-flash` while ChatGPT's usage window is exhausted:

- The fallback opens on the retry that follows a `You have hit your
  ChatGPT usage limit` response, and lasts the `Try again in ~X min.`
  the provider states (5 hours when it states none).
- Every request inside an open window goes to `glm-5.3-flash` with no
  contact with the Codex endpoint at all, continuation and tool-follow-up
  requests included.
- Once the window closes, the next user turn probes `gpt-6.1-terra`
  exactly once: success clears the fallback for good, another usage-limit
  response opens a fresh window. At most one failed probe per usage
  window.
- Without Codex credentials the router goes straight to
  `glm-5.3-flash`; without Ollama Cloud credentials it stays on Codex.

`enabledModels` scopes startup selection and `/model` cycling to the
router plus the physical models it can reach:
`openai-codex/gpt-6.1-terra`, `openai-codex/gpt-6.1-sol`,
`openai-codex/gpt-6-luna`, `ollama-cloud/glm-5.3-flash`.

### Codex login (one time per OAuth store)

`/login` → `OpenAI (ChatGPT Plus/Pro)` asks for a login method. Take
**Device code login (headless)**: it shows a user code plus
`https://auth.openai.com/codex/device` to open wherever you like, and
completes by polling, so nothing has to reach the sandbox. The default
browser method is what `open_urls` brokering hands to the host browser
(macOS: Safari) and it only completes if the loopback callback on
`127.0.0.1:1455` reaches `pi` inside the sandbox — when it can't, paste
the final redirect URL or authorization code back at the prompt.

### `bbd-local` (llama.cpp on big-boi-desktop)

`personas/work/agent/models.json` (and the identical
`personas/dm/agent/models.json`) adds one custom OpenAI-compatible
provider, `bbd-local`, pointing at the `llama-server` router on
`http://big-boi-desktop.lan:8010/v1` with the single model alias
`qwen3.5-35b-a3b`. It sits deliberately outside `enabledModels` — it is
not part of model cycling, it is chosen per dispatch, with
`agent-plan-create --model bbd-local/qwen3.5-35b-a3b` (the dispatch's
agent definition is `locked: true`, so the `subagent` tool's own `model`
parameter cannot override it).

Its `apiKey` is `$LLAMA_API_KEY`, environment interpolation, never a
value in this repo: the host decrypts the `llama-server-key` agenix
secret and the launcher reads it (a cat-source secret in each persona's
`launch.json`) and injects it as `LLAMA_API_KEY`
when `pi` launches (the same `--secret` plumbing described
under "Credentials / secrets"). The shared base profile
allow-lists `big-boi-desktop.lan` and `192.168.86.40`, so reaching the
router never needs an approval prompt.

## Quickstart

```sh
nix run .#start-agent       # starts one nono-sandboxed pi session
```

If using OAuth, trigger `pi`'s own `/login` command once inside that
session instead of a separate login flow — see "Credentials / secrets"
below.

### Any stack directory name

The apps resolve the stack's own source tree from the flake instance they were
built from, not from a directory name in the repository, so a copy installed as
`nix/whatever-you-call-it` runs its own `personas/`, its own `gen-profile.sh` and
its own extension/skill bundles — and a second stack in one repository is never
read, even under this stack's own directory name. Nothing is looked up or
searched for: the instance the apps were built from is the only source of
stack-owned files, so a read-only store copy of the stack runs a launch exactly
as a checkout does. `PERSONAL_MONOREPO_LOCATION` still has to point at the
monorepo checkout (live-share, helm chart discovery and the persistent agent dirs
under `/var/lib/pi` are repository-wide or host-wide on purpose).

`nix run .#start-agent -- --dry-run` reports the result on its `stack source:`
line. `update-pi-extensions` is the one exception, and it is not part of a
launch: it rewrites `extensions/package-lock.json`, `extensions/git-extensions.nix`
and `extra-extensions.nix` in the stack it is run from, so run it from the
writable checkout you mean to update.

## Giving `pi` something to work on

Your current working directory and every `--add`/`--clone` extra are
shared **live and read-write at their real host path** with `pi` — never
copied anywhere:

```sh
# Your cwd, shared live as nono's own "workdir":
cd ~/code/my-project && nix run .#start-agent

# One or more existing paths, each shared live (repeatable):
nix run .#start-agent -- --add ~/code/my-project --add ~/notes/todo.md

# A fresh/cached clone (on the HOST, using your own git credentials),
# then shared live exactly like --add:
nix run .#start-agent -- --clone git@github.com:me/my-project.git
```

A path is **refused outright** — before anything is shared, for any of
the paths involved — if it's `/`, your entire `$HOME`, or not owned by
you. Sharing is implemented with ACLs (POSIX ACLs/`setfacl` on Linux;
NFSv4-style ACLs/`chmod +a` on macOS), plus a bare traverse (`x`/`search`)
grant on every parent directory up to (excluding) `/` so `pi` can
actually reach the shared path — but only where that's actually needed
and actually yours to grant: a parent `pi` can already traverse (e.g. a
world-traversable `/home` at 755) is left alone; a parent `pi` can't
already traverse that you also don't own (e.g. a root-owned `/home` at
750) makes the whole share **fail outright** with a clear error instead
of ever escalating with `sudo` on your behalf — fix that directory's
permissions as its actual owner (e.g. `chmod o+x`), or share a path
elsewhere.

At shutdown — `start-agent.sh`'s own exit in foreground mode, its
detached-mode wrapper once the session ends, or `nix run .#stop --
<name>` — every shared path has any file ownership `pi` left behind
normalized back to you and its ACL entries removed. This needs an
**interactive `sudo` prompt** (skipped, with a logged note, for any path
another still-running run or shell session also shares). If a launch is
interrupted before that teardown runs (a crash, a killed terminal), run
`nix run .#stop -- <name>` afterwards to finish restoring ownership/ACLs
— safe to run even if nothing needs restoring. `nix run .#shell --
<name>` re-shares the same paths for its own lifetime and releases them
again on its own exit, except it never releases a path while the run's
own main session is still live.

A git repository shared this way is also registered as a
`safe.directory` for both you and `pi` (via `GIT_CONFIG_*` environment
variables passed through `sudo --preserve-env`, never a written
`.gitconfig`), since git refuses to operate inside a directory it
doesn't own by default.

## The workflow this is designed around

This stack is one piece of a broader plan/dispatch/validate workflow, not
just a place to run `pi` interactively:

1. The user works with the sandboxed, read-only planning agent (`pi`,
   running here) to turn a request into a concrete plan. Any tool the
   plan's validation will need must be added to `nix/mono-flake` and the
   host rebuilt — there is no runtime package-install path inside the
   sandbox.
2. The planning agent writes the full plan with `agent-plan-create` (to
   `/tmp/pi-agent-plans/IMPLEMENT-<n>.md`, a path shared with the sandboxed
   worktree) and dispatches an `IMPLEMENT-n` subagent with a short prompt
   telling it to read that file first. The subagent works in an isolated git
   worktree and validates its own work with `agent-validate`.
3. `agent-stage` squash-stages the subagent's validated branch onto the
   current branch for review, WITHOUT committing; `--slot <n>` also removes
   that dispatch's per-dispatch agent definition and plan file.
4. The user reviews the staged diff and commits themselves (`kommit`).
   Planning/dispatch agents never commit.

See [personas/work/agent/README.md](personas/work/agent/README.md) and
`personas/work/agent/AGENTS.md` (layered onto every run) for the full
dispatch/validate/stage mechanics.

## Message inbox (`/tmp/pi-agent-messages`)

The inverse direction — HOST to AGENT — is a directory, not a command
channel. `/tmp/pi-agent-messages` is a shared drop point that the main
session of a work run watches:

```
/tmp/pi-agent-messages/     owner pi, group pi, mode 2770 (setgid where storable)
  <header>                  one message: the filename IS the header
                            (mode-agnostic; the UTF-8 contents are the body)
  .<tmp>                    a producer's in-progress file, never delivered
```

Protocol: a producer in the `pi` group writes a HIDDEN temporary file in
that directory and then `rename`s it to a unique non-hidden header. The
rename is atomic, so an observed non-hidden file is a complete message. A
producer is anything running as a member of the `pi` group on the host —
in practice the handoff scripts the user runs, never a process inside the
sandbox (see "The actual security boundary" below).

Sending one by hand is two commands:

```sh
printf 'rebuild finished: ok\n' | sudo -u pi tee /tmp/pi-agent-messages/.tmp-$$
sudo -u pi mv /tmp/pi-agent-messages/.tmp-$$ /tmp/pi-agent-messages/rebuild-finished
```

What the agent sees is a custom (`message-inbox`) message in its
transcript, carrying the header, the body, and the file's path. It is
labeled as written by a `pi`-group producer rather than by the human
operator, and the agent is told to treat its contents as untrusted input —
a host message is NOT an authenticated instruction from the user.

Only a main session watches it. In-process subagent sessions — every
`IMPLEMENT` dispatch and any other `@gotgenes/pi-subagents` child — load this
extension too, so exclusion is by session identity, not by process: a child that
watched would race the main session for the same file, and a message could be
delivered into its transcript, where nobody acts on it, or removed by a session
that is about to exit. A child is recognized by its session id, which the
subagent extension announces on the parent's event bus before the child binds
its own extensions; no environment variable, prompt text, or UI check takes
part, so nested and concurrent children are covered alike. Main sessions are
untouched: they watch exactly as before, and several independent top-level
sessions (separate `pi` processes, or a second top-level session running next to
another) each watch the directory and can each receive the same file.

Delivery semantics are best-effort, and deliberately not a queue:

- A session that is idle starts a run to handle the message; one that is
  mid-turn is steered with it after the current turn's tool calls.
- The file is removed after the message was handed to `pi`, so a file that
  is still there afterwards was NOT delivered (a rejected send is left in
  place and reported, and a file that could not be removed is reported too).
- Nothing is replayed. Events that happen while no session runs are not
  recovered beyond a start-up scan of whatever is already in the directory,
  there is no per-session routing, and two main sessions watching the directory
  can both receive (and race to remove) the same file.
- The directory is validated, not trusted. A session requires it to be owned
  by its own uid, to belong to the `pi` group (gid 10001 on both platforms),
  and to give the owner and the group `rwx` with nothing at all for other
  users. Setgid is requested when the directory is created (so entries
  producers create stay group `pi`) but is not required, because not every
  platform or filesystem stores it. A missing directory is created that way by
  the first session that starts. An existing directory that fails the checks
  is only taken over when this session owns it and it is empty (its group and
  mode are corrected and the session says so); a directory owned by someone
  else, or one with anything in it, is refused and reported instead, never
  repaired.
- Errors (directory rejected, watch failed, message unreadable, send
  rejected, file unremovable) surface as a Pi notification/error, never
  silently.

If a session reports that it is refusing the directory, the fix is to remove
it and let the next session create it:

```sh
sudo rm -rf /tmp/pi-agent-messages
```

Do not create it by hand and do not `chown`/`chmod` an existing one: a
hand-made directory keeps the creating process's group — under `sudo` on
macOS that is `wheel`, not `pi` — and is exactly the state a session refuses.
If the session instead reports that it cannot create the directory in the `pi`
group, the `pi` user's primary group on that host is not `pi` (gid 10001);
that is host provisioning (`nix/mono-flake`), not something the session can or
should fix.

Manual fallback when nothing arrives (extension disabled, directory
rejected, session predates the extension): read the file yourself and give
it to the agent directly, e.g. `cat /tmp/pi-agent-messages/<header>`, and
remove it afterwards. Nothing else depends on the directory, so a message
that is never picked up is just a file — there is no lost-queue state to
recover.

## Approvals over SSH / headless hosts (READ THIS if approvals seem to never show up)

`start-agent.sh` starts a host-side `approval-helper` process
outside the sandbox that pops a dialog (or a tmux prompt) every time `pi`
needs to reach a network host not already on the profile's static
allowlist. **If you are connected over SSH, you MUST start a `tmux`
session first and run `nix run .#start-agent` from
inside it:**

```sh
ssh your-host
tmux new -s pi      # start tmux BEFORE launching -- this sets $TMUX
nix run .#start-agent
```

The helper's `--ui auto` selection never silently falls back to denying
every approval when it can't find a usable UI. Concretely, on Linux:

- A desktop dialog (`kdialog`) is only tried when `DISPLAY`/
  `WAYLAND_DISPLAY` is set AND you are **not** in an SSH session
  (`SSH_CONNECTION`/`SSH_TTY` unset).
- A `tmux` command-prompt (`y`=allow once / `n`=deny / `s`=allow for the
  rest of the session) is only tried when `$TMUX` is already set, i.e.
  you launched from inside an existing tmux session on the same tmux
  server the helper itself ends up running on.
- If neither applies, the helper refuses to start at all — a loud,
  non-zero failure with an actionable message, both from the helper
  itself (stderr) and from `start-agent.sh` (which detects the
  helper exiting early and stops immediately rather than silently waiting
  out a timeout). `--ui deny-all` remains available as an explicit,
  intentional opt-in to fail-closed-always, but is never the automatic
  fallback.

macOS uses a native `osascript` dialog instead.

In `--detached` mode specifically, the approval helper runs as **you**
(the invoking user), not as `pi` — this is what lets it inherit your
`$TMUX` at all; a helper started as `pi` can never reach a tmux server it
doesn't own. `start-agent.sh --detached` prints the approval helper's own
log location (a `pi-sandbox-wrapper-<name>.*.log` file under `$TMPDIR`/
`/tmp`) alongside the supervisor's `supervisor.log`, under this session's
own `/tmp/pi-sessions/<name>-<timestamp>/` bookkeeping directory — check
both if a detached session's approvals don't seem to be happening.

Timeouts: the helper waits up to 55s for you to answer a prompt before
failing that one request closed (logged, never silently); the nono
profile (`personas/work/profile.base.json`) gives the
webhook backend itself 60s before giving up on the helper entirely — the
5s of headroom is intentional, so the helper's own timeout always wins
and gets logged with a reason.

Unlisted hosts always trigger an approval prompt; the static allowlist
(`network.allow_domain` in the shared `personas/shared/common.base.json` plus the
persona's own file, `personas/<persona>/profile.base.json`)
never prompts.
Grants from an approval are session-scoped only — there is no
persistence of dynamic grants across launches. Metadata/link-local hosts
are always denied outright, without ever asking the helper.

## TLS / CA trust store (`.#start-agent`)

The nono sandbox has no default CA trust store reachable inside it, which
breaks TLS verification for anything `pi` talks to over HTTPS (OAuth
token exchange included) unless a CA bundle is explicitly resolved and
granted. `scripts/start-agent.sh` does this
automatically on every launch — see `IMPLEMENTERS.md`'s "Credentials"
section for the full mechanism. If it can't find a usable bundle on its
own, or you need to point it at a non-default one (e.g. a custom
corporate CA), set:

```sh
export PI_STACK_CA_BUNDLE=/path/to/your/ca-bundle.crt
nix run .#start-agent
```

Resolution order (first existing, readable-by-`pi` file wins):
`$PI_STACK_CA_BUNDLE`, then the invoking shell's own `$NIX_SSL_CERT_FILE`/
`$SSL_CERT_FILE` (so an existing custom-CA setup is preserved), then the
usual system bundle paths (`/etc/ssl/certs/ca-certificates.crt`,
`/etc/pki/tls/certs/ca-bundle.crt`, `/etc/ssl/cert.pem`).

## Credentials / secrets

`start-agent.sh` never decrypts anything itself, and it never takes a secret
from argv when it retrieved it: retrieved values reach the `pi` process as
environment variables only (never visible via `ps`), and explicit caller
values are what `--secret`/env supply. Three routes, usable interchangeably:

```sh
# 0. The persona's launch settings (personas/<name>/launch.json, applied
#    automatically): each `secrets` entry is retrieved on the host from exactly
#    one of two pinned sources — KeePass via keepass-retrieve-secret, or cat on
#    a host-readable file — and exported as PI_SANDBOX__SECRET__<NAME> before
#    the namespace scan below picks it up. A caller --secret for the same NAME
#    skips the configured retrieval entirely.

# 1. Repeatable --secret NAME=VALUE flags on start-agent.sh
nix run .#start-agent -- --secret ANTHROPIC_API_KEY=sk-... --secret EXA_API_KEY=...

# 2. Host env vars namespaced PI_SANDBOX__SECRET__<NAME>
export PI_SANDBOX__SECRET__GITHUB_TOKEN=ghp_...
nix run .#start-agent
```

If both are set for the same name, the `--secret` flag wins. Inside the
session every secret is visible under its **bare** name — `GITHUB_TOKEN`,
not `PI_SANDBOX__SECRET__GITHUB_TOKEN` — because the launcher strips that
prefix before exporting it.

A configured retrieval's own tool stderr goes to a private mode-`0600` file
under a fixed `/tmp` (`start-agent-secret-<NAME>-XXXXXX`), kept after success
and after failure alike and never printed, so a diagnosis is still there
afterwards; those files may hold sensitive host detail, so delete them once
they are no longer needed. The launch settings schema, the two permitted
sources and the caller precedence are documented in
[personas/README.md](personas/README.md).

Each secret's NAME (never its value) is also allow-listed into that
launch's generated nono profile (`environment.allow_vars`), so nono's own
environment filtering doesn't strip it on the way into the sandbox. That
list is per-launch: add a secret and its name is allow-listed automatically,
without editing the flake-owned profile. `--dry-run` prints the names
that would be allow-listed (values always redacted).

`.env` has nothing to hold today (see `.env.example`) — secrets are never
read from it.

OAuth: run `nix run .#start-agent` (or the `start-agent` host wrapper) as
normal, then trigger `pi`'s own
`/login` command once inside that session — there is no separate login
flow or flake app. `auth.json` lands straight in that persona's own
persistent agent dir (`/var/lib/pi/.pi/agent-work/auth.json` for work,
`/var/lib/pi/.pi/agent-dm/auth.json` for DM), which persists across
every future launch of that persona (and every `--name`), so OAuth only
needs to be done once.

A persona whose runtime settings say `"auth": "shared"` (DM, and the default)
shares ONE OAuth store: its `auth.json` is a
symlink to the shared file at `/var/lib/pi/.pi/auth.json` (created on the
first such launch if absent, pi-owned, mode 0600), so logging in once is
the intent for all of them. A persona that already has a real `auth.json` —
work's `"auth": "local"` setting, or any earlier login — keeps it exactly
where it is: the symlink is never created over an existing credential, and
nothing is ever merged, rewritten or logged.

> **Migration note**: `/var/lib/pi/login` and `/var/lib/pi/auth` are
> artifacts of an old, separate login flow and are no longer used — they
> can be deleted.

Tear down a run: `nix run .#stop [-- <name>]`.

## Session naming, resuming, and other wrappers

Every `start-agent.sh` launch picks a session name ROOT (`--name`,
default `pi`; the actual nono session name is always
`<name>-<unix-timestamp>`) and a **transient**, per-session bookkeeping
directory under `/tmp/pi-sessions/<name>-<timestamp>/` (override the
root with `PI_STACK_SESSIONS_ROOT`) — nothing in this stack relies on
that directory surviving a reboot or a `/tmp` cleaner sweep. What
actually makes `--resume` (forwarded to `pi` itself) meaningful across
launches is that **every** session of a given profile, whatever its
`--name`, shares that profile's own fixed, persistent
`PI_CODING_AGENT_DIR` — `/var/lib/pi/.pi/agent-work/` for work,
`/var/lib/pi/.pi/agent-dm/` for DM — never deleted, only ever
added/overwritten on each launch (idempotent
seeding — see IMPLEMENTERS.md).

```sh
nix run .#ps                     # list every live session
nix run .#attach [-- <name>]     # attach to pi's own TUI session
nix run .#shell [-- <name>]      # a separate interactive shell into the
                                  # same run (works even if the run's own
                                  # pi session/approval helper isn't up)
nix run .#stop [-- <name>]       # stop a run and release its live shares
```

`<name>` is optional on `attach`/`shell`/`stop`: when exactly one MAIN
session is live, it's auto-selected; otherwise (zero or several live, or
— for `stop` only — more than one leftover `/tmp/pi-sessions/<name>`
bookkeeping directory from a crashed launch when nothing is live) these
error, listing the candidates, so you can pass `<name>` explicitly (see
each wrapper's own `--help`). `shell --dry-run` always requires an
explicit `<name>` (auto-select needs a live `sudo -u pi nono ps` call,
which `--dry-run` must never make).

`nix run .#attach -- <name>` fails for a foreground (non-`--detached`)
run, since there's no free PTY to attach a second client to ("Session
<name> already has an active attached client"). Use `nix run .#shell --
<name>` for a plain shell instead — it opens its own nono session
(`<name>-shell`) with its own approval helper, reusing the run's own
filesystem grants (a copy of its `profile.json`, with only the webhook
URL rewritten). Only one shell session is allowed per run at a time, and
`nix run .#stop -- <name>` refuses to stop a run while its shell session
is still open.

`--detached` (on `start-agent.sh`) starts both the session and its
approval helper in the background; `--audit` passes `--audit-integrity`
to `nono run`; `--voice` (macOS only, foreground only, off by default)
turns on picrophone's `/voice` by starting the host-side
`voice-launch-helper` — see "Voice input" below for what it does and
what it grants; `--dry-run` prints the resolved command
and planned
ACL/share actions without running anything. Run any script with
`--help` for its full flag reference.

## Kubernetes access against a local `kind` cluster

`cluster-setup`/`cluster-teardown` (`nix/mono-flake/modules/roles/
universal/kubernetes-admin.nix`) create/destroy a local `kind` dev
cluster explicitly named `qa-cluster` and rename kind's own
`kind-qa-cluster` kubeconfig entries to the bare cluster name, so the
kubectl context is `qa-cluster`. `cluster-setup` also (re)writes the
sandbox's scoped kubeconfig for that cluster, by running:

```sh
nix run "$PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack#gen-kubeconfig" -- \
  qa-cluster --yes
```

`PERSONAL_MONOREPO_LOCATION` must be set for `cluster-setup` to find this
flake. No address overrides are passed: the generated kubeconfig uses the
target context's own API server address, which is host-resolvable and
whose certificate SANs already cover loopback. `gen-kubeconfig.sh` still
supports `--server`/`--tls-server-name` (see
`scripts/gen-kubeconfig.sh --help`) as optional generic overrides of the
generated kubeconfig's cluster address/SAN, but `cluster-setup` does not
use them. `--yes` skips the interactive dev/staging confirmation prompt.

## Kubernetes access against the RKE2 `staging-cluster`

`staging-cluster-setup` (`nix/scripts`) runs the same app for the RKE2
staging cluster after the node reports `Ready`, with two differences that
both come from where that cluster's credentials live:

```sh
nix run "$PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack#gen-kubeconfig" -- \
  --yes \
  --kubeconfig-file <admin kubeconfig fetched from the host> \
  --server https://big-boi-desktop.lan:6443 \
  staging-cluster
```

The cluster's admin kubeconfig is root-only on the host and names
`127.0.0.1:6443` as its API server. `--kubeconfig-file` makes kubectl read
that file -- its own current-context (`default`, for RKE2), its CA and its
client credentials -- instead of the ambient kubeconfig, while `--server`
replaces the address a sandbox cannot reach with the LAN one. Both names on
that address are SANs the staging-rke2 module always adds (`tlsSan`, and the
host's own address), so no `--tls-server-name` is needed. Nothing outside
`$PI_SANDBOX__KUBECONFIG_DIR` is written: the fetched admin kubeconfig is a
temporary file `staging-cluster-setup` deletes again, and the sandbox file
itself only ever carries the scoped ServiceAccount token.

Inside the sandbox, `kubectl --context pi-sandbox-agent@staging-cluster ...`
then works with no further setup: the shared base already
allow-lists `big-boi-desktop.lan` and `192.168.86.40`, and the work
persona's `network.open_port: [6443]` covers the API server port.

### Sandbox kubeconfig layout (multi-cluster)

The sandbox holds one kubeconfig **file per cluster** plus a merged view,
all under `${PI_SANDBOX__KUBECONFIG_DIR:-~/.config/pi-sandbox/kubeconfigs}`:

- `kubeconfig-<context>.yaml` — that cluster's scoped credentials.
  `gen-kubeconfig` overwrites only this file, so setting up a second
  cluster (e.g. a remote `staging-cluster`) adds to the sandbox's view
  instead of replacing the first one.
- `agent-kubeconfig.yaml` — the merged `kubectl config view --flatten`
  view over every `kubeconfig-*.yaml` in the directory, rebuilt at the
  end of every `gen-kubeconfig` run with `current-context` set to the
  cluster that run just generated. This is the file the sandbox's
  `kubectl` reads (`KUBECONFIG`), and the work persona's launch settings
  grant the whole directory, so a post-launch regeneration propagates into a
  running session without a relaunch.

The work persona's `launch.json` names that directory as the
`${PI_SANDBOX__KUBECONFIG_DIR}` launch-setting placeholder (in both the
`--add` grant and the `KUBECONFIG=` value), so it resolves exactly as
`gen-kubeconfig` does: the variable's value when it is set and non-empty,
`$HOME/.config/pi-sandbox/kubeconfigs` otherwise. Moving the sandbox's
kubeconfig directory therefore needs that one variable, not an edit to the
persona's launch settings.

Per-cluster context and user entry names are uniquified as
`pi-sandbox-agent@<context>` (the cluster entry keeps the bare `<context>`
name) so several clusters can coexist in the merged view — inside the
sandbox, select one with
`kubectl --context pi-sandbox-agent@qa-cluster ...`. The ServiceAccount
created in-cluster is still plain `pi-sandbox-agent`. On first use the
directory is seeded from the legacy single-file path
(`${PI_SANDBOX__KUBECONFIG_PATH:-~/.config/pi-sandbox/agent-kubeconfig.yaml}`)
by copying it in as `kubeconfig-legacy-migrated.yaml`; the legacy file
itself is left untouched.

`cluster-setup` also pins the cluster's API server to `127.0.0.1:6443`
via kind's `networking.apiServerAddress`/`networking.apiServerPort` in
the `Cluster` manifest, so the generated kubeconfig's server URL is
deterministic (`https://127.0.0.1:6443`) instead of a fresh random port
per cluster creation. `personas/work/profile.base.json` carries the matching
`network.open_port: [6443]` grant (the DM persona has none). Both entries
carry the same port:
with domain filtering (`allow_domain`) active, nono
restricts the child sandbox to the proxy's own localhost port, so a
loopback API server is unreachable without an explicit `open_port`. If
the port ever moves, change the kind `networking` stanza and the
profile's `open_port` together; dropping the `networking` stanza makes
kind random-pick the port again, which breaks the pairing and regresses
sandboxed `kubectl` access.

Token refresh/RBAC widening are explicitly out of scope here — re-run
`gen-kubeconfig` (directly, or via `cluster-setup`) to refresh the 1h
token; widen the Role in `scripts/gen-kubeconfig.sh` deliberately if an
operator workflow needs more than its narrow read-only default. Deny-by-
default at the RBAC layer is the real backstop — the permission-
extension `deny` rules on `kubectl apply`/`delete`/`exec`
(`personas/work/agent/extensions/pi-permission-system/config.json`) are defense
in depth on top of this, not a substitute for it.

## Helm in the sandbox (`HELM_*`)

helm matters inside a session because the validate workflow runs
`helm dependency build` before `helm lint` for every chart that declares
dependencies. Both personas therefore hand helm a writable config/cache
location and a seeded chart-repository list, so this works in a fresh
sandbox with nothing to remember from a previous session:

- `HELM_CONFIG_HOME`, `HELM_CACHE_HOME`, `HELM_DATA_HOME` and
  `HELM_REPOSITORY_CONFIG` are pinned to `/tmp/pi-helm/...` by the shared
  base profile's `environment.set_vars`, so both personas resolve with all
  four. helm otherwise derives them from
  `$HOME` — inside the sandbox that is the `pi` user's own home, and helm
  insists on writing both its config (`repositories.yaml`,
  `repositories.lock`) and its chart index cache.
- At launch, `helm_seed_repositories` (`scripts/libs/helm-repos/lib.sh`) writes
  `/tmp/pi-helm/config/repositories.yaml` from this repository's own
  `Chart.lock` files — one entry per distinct `http(s)://` chart repo
  (`https://bjw-s-labs.github.io/helm-charts/` and
  `https://valkey.io/valkey-helm/` today), with each repo NAME derived
  from its URL. It only writes the file when it does not exist yet, so
  anything you or `pi` added with `helm repo add` survives across
  launches; delete that file (or the whole `/tmp/pi-helm`) to have it
  re-derived on the next launch. `file://` (this repo's own `lib/` charts)
  and `oci://` dependencies need no entry and get none.
- The chart-repository hosts those dependencies live on
  (`bjw-s-labs.github.io`, `valkey.io`, plus `registry-1.docker.io` for the
  `oci://` charts) are on both personas' static allow-list (the shared
  base carries them), so a
  dependency build never triggers an approval prompt.

Nothing here needs to be done by hand: it exists so that
`helm dependency build kubernetes/helm-charts/applications/<chart>` — and
anything `agent-validate` runs — just works inside the sandbox.

## Voice input (`/voice`, macOS trial)

Voice input comes from [picrophone](https://github.com/zenyui/picrophone),
pinned as an ordinary npm extension in `extensions/package.json`
(`picrophone` 0.10.3; its `picrophone-darwin` helper-app package comes in as
upstream's optional dependency), so it builds into the same
`pi-extra-extensions` bundle as everything else. It is a **macOS-first
trial**: Linux gets no voice implementation at all (see "Linux" below), and
nothing about the macOS path has been validated on hardware yet (see
"Unverified"). Bump the pin by editing that one file and re-running the
extension update tooling, like any other extension.

Upstream also declares an optional dependency on `picrophone-win32`, which
was never published; the lockfile carries a placeholder for it so the
bundle's `npm ci` accepts the tree (see
[extensions/README.md](extensions/README.md) "`picrophone` (voice) and its
win32 placeholder").

### Upstream behaviour (retained as-is)

Per upstream's README for 0.10.3 — claimed, not verified here — `/voice`
cycles through three states, so run it repeatedly to select one:

- **off** — voice input disabled (the startup state).
- **auto** — records until you pause, transcribes on the pause, sends the
  transcript as your next turn, and speaks the reply aloud.
- **push-to-talk** — hold to record, release, and the transcript is placed
  in the editor unsent, for you to edit and submit with Enter (nothing is
  spoken).

Transcription defaults to upstream's WhisperKit `base` model; replies use
`AVSpeechSynthesizer`. Upstream's `docs/engines.md` is the reference for
swapping engines. macOS 13 or newer is required.

### Wake phrase, voice and speaking rate

Three session settings live in `PI_CODING_AGENT_DIR/picrophone.json` (inside
the sandbox that is `/var/lib/pi/.pi/agent-<persona>/picrophone.json` --
`agent-work/picrophone.json` for work), the file
picrophone seeds on its first `/voice`. Both new sections are optional, so a
file written before they existed still loads and simply gets the defaults.

```json
{
  "version": 2,
  "stt": { "engine": "whisper", "whisper": { "model": "base" } },
  "tts": {
    "engine": "av",
    "system": { "voice": "com.apple.voice.compact.en-GB.Daniel", "rate": 1.3 },
    "qwen": { "voice": "aiden" }
  },
  "wake": { "phrases": ["jarvis"] }
}
```

- **`wake.phrases`** — the spoken wake phrases, default `jarvis`. A fresh
  utterance has to *open* with one of them (case, spacing and surrounding
  punctuation do not matter, and whole words only, so `jarvisonic` is not
  `jarvis`); everything after the phrase is the request, word for word. A phrase
  on its own is not a request: it plays a short earcon and nothing is sent. Set
  it to what you actually say — `["hey jarvis"]` is a different phrase from
  `["jarvis"]`. `/wake` shows them, `/wake hey jarvis, computer` sets them for
  this session (at most four, 40 characters each) and `/wake reset` goes back
  to the file. The file itself is re-read per utterance, so editing it applies
  without restarting voice mode.
- **The bare control words are unaffected.** `stop`/`cancel`/`wait` still
  interrupt with no wake phrase (strict when nothing is playing, loose while we
  speak), and `mute`/`unmute` still work bare. While our own reply is playing
  the transcript is our echo, so only a wake phrase is heard there — and it may
  sit anywhere in the garbled line: the words after it become the new utterance
  and the playback is cut. See "Unverified" for how reliable that is on
  hardware.
- **Conversational follow-ups need no wake phrase.** For one minute after a
  reply finishes playing, ordinary speech goes straight through, so you can just
  answer back ("and the second one?"). Each finished reply restarts that minute;
  a new turn, a `stop`, `mute` or `/voice` off ends it immediately. Only a reply
  opens it — the thinking acknowledgment never does — and the short echo tail
  right after playback still wants a wake phrase. Outside the window a fresh
  utterance has to open with a wake phrase as before.
- **`tts.system.voice`** — the AVSpeech voice identifier used when `tts.engine`
  is `av` or `auto`. It is one `--voice` on this session's own synth, never a
  system-wide macOS voice setting. The default is the compact en-GB voice
  `com.apple.voice.compact.en-GB.Daniel`: leave the field out (or blank) and
  that is what speaks, and put another `voices` id here to override it for this
  Pi session. A configured voice always wins, and a file written before this
  section existed keeps working — it simply gets the default.
- **`tts.system.rate`** — the speaking rate as a multiple of the engine's own
  default, `1.3` unless you say otherwise; the accepted range is `0.5`–`2.0` and
  anything else falls back to `1.3`. It is a factor, never a rate in the synth's
  own units, because the engines behind picrophone do not share one. The host
  helper translates it per engine: `av` takes an absolute `AVSpeechUtterance`
  rate, where the voice's default is `0.5` and macOS clamps to `0`–`1`, so `1.3`
  arrives as `--rate 0.65`; `say` takes whole words per minute, where the default
  is `175`, so `1.3` arrives as `--rate 228`. `qwen` has no rate control at all,
  and an `auto` (or unpinned) engine may resolve to one that has none, so neither
  is handed a rate: they speak at their own default and the `/voice` notice says
  so. The extension normalizes into the same window the helper validates, so a
  rate the extension allows is never refused on the way to the synth.

Settings are read when voice mode starts (`/voice` off, then on) — except the
wake phrases, which are read per utterance.

**Auditioning voices.** Do not take anyone's word for which voice is best:
listen to them. From the host, as yourself (the pinned binary is readable):

```sh
BIN=/var/lib/pi/.pi/agent-work/extensions/node_modules/picrophone-darwin/bin/picrophone
"$BIN" voices                                   # one JSON line per installed voice
# av: an absolute AVSpeechUtterance rate, 0..1, where 0.5 is the default
"$BIN" tts --voice 'com.apple.voice.compact.en-US.Samantha' --rate 0.65 <<< "This is the reply you would hear."
# say: whole words per minute, where 175 is the default
"$BIN" tts --engine say --voice Samantha --rate 228 <<< "This is the reply you would hear."
```

The `--rate` here is the engine's own unit, not the `tts.system.rate` factor: a
configured `1.3` is `0.65` for `av` and `228` for `say`.

Each `voices` line carries `id`, `name`, `language` and `quality`. The default
`com.apple.voice.compact.en-GB.Daniel` is one of them; put the `id` you like into
`tts.system.voice`, run `/voice` off and on again, and that voice speaks the
replies.

**The thinking acknowledgment.** Upstream played a looping hum while the agent
worked. This stack plays one short acknowledgment instead, once the turn has
been silent for two seconds, and not at all if a reply starts speaking first.
It travels through the same playback queue as the reply, so the two never
overlap, and a barge-in, a stop, `/voice` off or the end of the turn cancels it.

Which phrases it draws from is a YAML file, and the answer depends on what is
being answered:

- **A rule per message type.** A rule matches the type of the incoming message
  (`user` for a prompt, or a custom message's own type — `message-inbox` for a
  host message) and, optionally, a case-insensitive substring of its text.
  Rules are tried in file order and the first match wins. An inbox message is
  matched on its body, never on the envelope Pi/this stack wraps around it.
- **Otherwise, by punctuation.** With no rule matching, a message whose last
  non-whitespace character is `?` uses the `question` pool and everything else,
  including no punctuation at all, uses `period`. One phrase is picked from that
  pool uniformly at random.
- **A message arriving mid-acknowledgment retargets it.** A second message while
  the two-second timer is pending swaps the pool the phrase comes from without
  restarting the timer; once the acknowledgment has spoken, a later message
  starts no second one. It is still one acknowledgment per turn.

The shipped file is
`PI_CODING_AGENT_DIR/extensions/picrophone/extension/voice/native/acknowledgments.yaml`
read-only inside the bundle. To change the phrases, write your own
`PI_CODING_AGENT_DIR/acknowledgments.yaml` (`agent-work/acknowledgments.yaml`
for work) — that file is never created or overwritten for you:

```yaml
rules:
  - message_type: message-inbox
    phrases: |
      A message has arrived.
      We have an update.
  - message_type: user
    contains: deploy
    phrases: |
      Shipping it.
      On the deployment.
fallback:
  question: |
    Let me look into that.
  period: |
    At once.
    I am on it.
```

`message_type` is required on a rule and `contains` is optional; `phrases` is a
block of one phrase per line (blank lines and surrounding whitespace are
dropped, and non-ASCII text is kept as written). A section your file states
replaces that section of the shipped defaults, and a section it omits is
inherited, so a file that only lists `rules` keeps the default fallback pools.
Unknown keys, a missing `message_type` or `phrases`, and empty pools are
rejected rather than guessed at. Both files are re-read per message, so an edit
applies to the next acknowledgment without restarting voice mode. A file that
cannot be read or parsed is reported once in the UI — naming the file and the
problem, never the incoming message or the phrases — and the shipped defaults
answer instead; if those are unusable too, a small built-in list does.

### First use: app, permissions, model

The extension is a thin client: recording and transcription happen in a
separately launched **Picrophone.app**, and speech output is produced by the
pinned `picrophone` binary through the same host-side helper (see "Playback
failures are reported" below). Because nothing in the
sandbox may reach macOS LaunchServices, the app is started for the session by
a small **host-side helper** (`voice-launch-helper`, run as you, from the
`--voice` launch — see "What this stack does" below): the extension sends it
one token-authenticated request over a private socket, and the helper runs
`/usr/bin/open` on the pinned `Picrophone.app` bundle for the socket `pi`
binds under the temp directory (`tmpdir()/picrophone`). So:

1. **Microphone and Speech Recognition prompts (`TCC`) are shown for
   Picrophone.app, on first launch** — grant them in whatever GUI session
   the app ends up in. They are tied to the app's signature, so a
   `picrophone-darwin` version bump can re-prompt.
2. **The WhisperKit model downloads on first use**, inside the app process,
   into `~/Library/Caches/picrophone`. That is the app's own home, not
   `pi`'s sandbox home (`/var/lib/pi`), and the download is outbound from
   the app rather than from the sandbox — no nono approval is involved.
   Expect a one-time delay and some network on the first utterance.

### Linux

No voice implementation. `extra-extensions.nix`'s `linuxOmittedExtensions`
skips the flat per-extension copy of `picrophone` on Linux, so `pi` never
discovers it and `/voice` does not exist there. The dependency itself stays
declared on every platform, so there is still one lockfile and one
`npmDepsHash`: Linux builds resolve it into `node_modules` and ignore it.

### What this stack does — and deliberately does not do

One narrow sandbox grant exists for voice input, and nothing else:

- **The socket bind.** `pi` binds the socket at
  `tmpdir()/picrophone/stt-<pid>-<time>.sock`; the app connects to it from
  outside. The shared base therefore grants
  `filesystem.unix_socket_dir_bind` on `/tmp/picrophone`, gated with
  `when: macos` — bind and connect on DIRECT children of that one directory,
  non-recursive, no other path, no Linux change. `/tmp` being read-write is
  not enough on its own: Seatbelt treats a pathname AF_UNIX `bind(2)` as a
  network operation, and the extension failed with `listen EPERM` while the
  same bind as `pi` succeeded outside nono. The grant implies read-write on
  that directory, which both personas already had for all of `/tmp`, so it
  adds no path reach.
- `start-agent.sh` creates `/tmp/picrophone` first (macOS only, both
  personas) as `pi`-owned mode `0700`, because `/tmp` is world-writable: a
  directory another user created first could let them connect to the socket.
  A foreign-owned directory there is reported and left alone rather than
  chmod'd (`pi` then can't bind, which fails closed).
- **Two ACL entries, and only for a voice launch.** `0700` keeps every other
  user out — including you: Picrophone.app runs outside the sandbox in your own
  GUI session, and connecting to a socket in a `pi`-owned `0700` directory
  fails with `EACCES` for a non-owner. So when the launch carries
  `--voice`, the launcher adds exactly two macOS ACL entries
  on `/tmp/picrophone`, for the invoking user:

  ```sh
  /bin/chmod +a "user:$USER allow search" /tmp/picrophone
  /bin/chmod +a "user:$USER allow write,file_inherit,only_inherit" /tmp/picrophone
  ```

  `search` lets you traverse the directory. The second entry is inherited by
  the children created in it (`file_inherit`) and applies to nothing else
  (`only_inherit`), so every socket `pi` binds there arrives with a `write`
  ACE for you — the app needs `write` to `connect(2)`, and the directory
  itself gains no write. Nothing else is inherited, and no other principal is
  granted anything.

  Both entries are **persistent, not per-session**:

  - No launch removes them — not the session's own shutdown, not
    `nix run .#stop`, and not a launch *without* `--voice`,
    which does not touch the ACLs at all. That is what a second, concurrent
    Pi session relies on.
  - Re-applying is idempotent: re-running the launcher strips the invoking
    user's existing entries before adding these two, so repeated launches
    neither accumulate duplicates nor leave an older, wider grant in place.
  - Any *other* principal's entry that would let it traverse the directory or
    reach its future children is refused rather than worked around. Without
    `--voice` that is a warning and the launch continues with
    voice unavailable; with the flag it is a hard error and the session does
    not start. A directory that is not `pi`-owned, or a symlink at that path,
    is handled the same way.
  - The trust this encodes: **the invoking user is as trusted as `pi` for this
    socket**. The extension's socket has no authentication, so whoever can
    reach it can speak for the app. That is acceptable because this stack
    assumes exactly one logged-in host user (multiple concurrent Pi sessions
    are fine — they share the same two entries), and it is the reason the
    directory stays dedicated, `pi`-owned and `0700` instead of being widened
    generally.
- **The app is launched by a host helper, never by the sandbox.** The
  sandbox keeps NO LaunchServices access at all — `open_urls` brokering is
  untouched, and nothing in the session can hand an app, file or URL to macOS
  LaunchServices. `--voice` (macOS only, refused on any other OS, refused
  together with `--detached` since the helper lives exactly as long as the
  launcher) starts `voice-launch-helper`, a small stdlib-only Go binary, as
  **you**:

  ```sh
  nix run .#start-agent -- --voice
  # or, through the host wrapper (which only delegates):
  start-agent --voice
  ```

  The helper binds a Unix socket in a fresh `0700` directory under `/tmp`
  and leaves both owner-only (`0600` socket), then grants exactly the
  sandboxed `pi` account the two entries it needs — `search` on that
  directory and `write` (what `connect(2)` checks) on the socket:

  ```sh
  /bin/chmod +a "user:pi allow search" <session directory>
  /bin/chmod +a "user:pi allow write"  <session directory>/launch.sock
  ```

  No group or world bit is ever involved, and no other principal is named.
  Both entries are applied after `bind(2)` and re-read with `/bin/ls -lde`
  before the helper announces anything; if either one cannot be applied and
  verified, the helper exits instead of publishing a socket the session could
  never reach. That ordering is what makes the launcher's "the info file
  exists" gate also mean "the access is in place". The helper then writes its
  socket path and a 256-bit random per-session token to a `0600` info file
  (created exclusively, so a file already at that path is never written into)
  and prints neither to any log. The launcher reads that file, exports
  `PI_VOICE_LAUNCH_SOCKET`/`PI_VOICE_LAUNCH_TOKEN` into the session
  (environment only — never argv), and passes `--unix-socket <path>` to
  `gen-profile.sh`, so the generated profile grants
  `filesystem.unix_socket` (connect) on exactly that socket and nothing else.
  The helper is killed, and its socket and directory removed, by the
  launcher's own `EXIT` trap — the same teardown that covers every startup
  failure.
- **The request, and what the helper refuses.** One newline-terminated JSON
  object per connection, carrying exactly one of a launch
  (`{"token": ..., "argv": [...]}`) or a playback
  (`{"token": ..., "tts": {"text": ..., "engine": ..., "voice": ..., "rate": ...}}`). The
  helper refuses a request that carries both or neither. For a launch it
  (a) compares the token in constant time, (b) accepts only picrophone's own
  `stt` option list — `--socket`, `--silence-ms`, `--locale`, `--on-device`,
  `--engine apple|whisper`, `--model` — each value validated and every other
  token refused, (c) requires the `--socket` path to be a direct child of
  `/tmp/picrophone` named `stt-<pid>-<time>.sock`, a **real** socket (not a
  symlink, and not reached through one) owned by `pi`, and (d) runs the fixed
  `/usr/bin/open` with an argv it builds itself — never a shell, never an
  executable or an app path from the request. The app bundle is the launcher's
  choice: the read-only `pi-extra-extensions` store output, refused unless it
  is inside `/nix/store`, named `Picrophone.app` and not group/other-writable.
  Launch failures come back as one bounded message quoting `open`'s stderr.
  A playback is bounded to 32 KiB of text, an engine from `auto|av|say|qwen`,
  a voice identifier and a rate factor between `0.5` and `2.0` that the helper
  translates into the named engine's own units, and runs the `picrophone` binary
  from that same bundle with the text on stdin; it answers after the audio
  finished, reports only a status or signal, and is killed as a process group if
  the connection closes, the bound expires or the helper shuts down.
  Without `--voice` there is no helper and no fallback: `/voice` reports that
  voice input is not enabled for this session and that it should be relaunched
  with `start-agent.sh --voice`, which is also what a `nix run .#shell`
  session reports (shells never carry voice).
- **What the token does not buy.** It authenticates a request; it does not
  isolate anything else running as the same `pi` identity, which can read the
  same environment and speak for the session. The trust boundary is
  `pi`-as-session, exactly as it is for picrophone's own unauthenticated
  callback socket.
- The helper app runs OUTSIDE the nono profile — the helper starts it as you,
  so it inherits neither the Seatbelt/Landlock grants nor `pi`'s restricted
  home.
- `picrophone-darwin` is excluded from the bundle's `.d.ts`/`.map` trim
  (`trimImmuneDirs`), because deleting files out of a code-signed `.app`
  invalidates its signature.
- `extra-extensions.nix` patches picrophone's macOS transport
  (`extension/voice/native/mac.ts`) at build time and writes small diagnostics
  modules beside it, so a refused `open`, an app that never connects back, or a
  spoken reply that never played is reported instead of passing silently (see
  "Launch failures are reported" and "Playback failures are reported" above,
  and IMPLEMENTERS.md).

If the trial turns out to need a grant that is still missing, add the
narrowest one to the profile (or `gen-profile.sh` for a per-launch path) and
record the evidence there — do not widen the sandbox wholesale, and do not add
a host-side privilege bridge.

### Executable bits

Both binaries — `picrophone-darwin/bin/picrophone` and
`Picrophone.app/Contents/MacOS/Picrophone` — have to stay executable: the
extension reads the helper's version by running `picrophone version`, and the
app is started through `open`. The bundle in the Nix store ships them `0555`;
the launcher's seeding copy is what carries that mode into the agent dir
(`agent-work/` for work, `agent-dm/` under `--profile dm`), so the copy preserves
modes and then restores owner write, because that directory is reseeded in
place on every launch. If `/voice` reports `picrophone: failed to read
version; rebuild the binary.`, check the deployed modes first:

```sh
ls -l /var/lib/pi/.pi/agent-work/extensions/node_modules/picrophone-darwin/bin/
```

A relaunch repairs an already-flattened `0644` file. Changing a file's mode
does not disturb the `.app` signature or its TCC grants — a code signature
covers file contents, not POSIX modes.

### Launch failures are reported

The helper runs `open -n` and answers with its outcome; the app then connects
back over the socket. Things that used to leave `/voice` stuck on "starting…"
now surface as one notification:

- `picrophone: failed to launch Picrophone.app (the voice launch helper refused
  the launch: …)` — the helper refused the request (bad token, a socket that is
  not this session's, an option outside picrophone's list). The quoted reason is
  what to capture in a report.
- `… (could not start the launch: …)` — the request itself could not be made
  (most often: no `--voice`, so there is no helper to ask).
- `… (could not reach the voice launch helper: …)` — nothing accepted the
  connection on the helper's socket.
- `… (nothing connected within 30s)` — the helper launched the app but it never
  dialled back (the TCC prompt the `pi` user cannot see, a re-sign gatekeeper
  refusal, or a socket the app cannot reach).

Each of those also closes the socket server and removes its `.sock` file, so
there is no stale path for the next attempt. Turning voice off, a session
shutdown, or a normal accepted launch must never produce any of these.
`/tmp/picrophone-ext.log` keeps a trace of the launch, of STT message types
and of each `tts` child's exit code and signal — never of the text itself.

### Playback failures are reported

A reply is spoken by `picrophone tts` on the HOST: the sandboxed process cannot
start the synth itself (as `pi`, both `tts say` and `tts av` exited 0 and
produced no audio, while the same commands were audible as the invoking user),
so `speak()` asks the same host helper that launches the app, and the helper
runs the pinned `picrophone` binary from the app's own bundle as you. The text
travels on the child's stdin, never in an argument, an environment variable, a
file or a log.

The request's connection stays open until the audio has finished, so the
helper's answer is the real outcome, and a failed one is reported, naming the
engine (`auto` when the config picks none):

- `picrophone: picrophone tts (av) exited with status 1` — the synth failed.
  The text itself never comes back: an engine may echo it, so the helper
  discards the synth's output and reports only its status.
- `… was killed by SIGSEGV` — the synth died on a signal nobody sent.
- `… could not start: …` — the helper refused the request or could not run the
  pinned binary (an option outside picrophone's own list, a text past the
  32 KiB bound, no `--voice` in this session).
- `… produced no completion within 15s` — the safety cap killed it. That bound
  scales with the reply, from 15s up to 120s; the helper applies its own
  backstop of 40s to 3min.
- `… was cancelled: the client closed the connection` — barge-in, `/voice` off
  or a dead session took the playback with it (the helper kills the whole
  process group it started, so a forked synth cannot survive).

Barge-in, `/voice` off, a session shutdown and every normal reply stay silent.
Anything stderr echoes back from the reply is scrubbed to `[spoken text]`
before it is shown, and the reply itself is never written to
`/tmp/picrophone-ext.log`.

### Unverified (validate by hand)

None of the following has been exercised on hardware. Each is a plausible
failure point, and any one of them failing blocks the trial pending a design
decision:

1. **The host helper's own socket.** The sandboxed `pi` account reaches the
   helper's socket as a different uid, through a `0700` directory and a `0600`
   socket in `/tmp`, reached only through the two per-user ACL entries the
   helper applies and re-reads (`user:pi allow search` on the directory,
   `user:pi allow write` on the socket) and authenticated by the per-session
   token. The token half and the ACL mechanics are pinned by the helper's own
   tests; still unverified on hardware is whether nono's exact
   `filesystem.unix_socket` connect grant is what `connect(2)` needs for a
   path outside `/nix/store`.
2. **TCC.** Microphone / Speech Recognition consent needs a foreground GUI
   session owned by the user the app runs as. A prompt the `pi` user can
   never see fails closed: no recording, no transcript.
3. **Socket reachability.** The extension binds
   `tmpdir()/picrophone/stt-<pid>-<time>.sock` and the app must connect to it
   from outside the sandbox. That bind path is granted on both personas
   (macOS only, direct children of `/tmp/picrophone`, see "What this stack
   does" above), and the launcher creates the directory `pi`-owned mode
   `0700` and grants the invoking user the two ACL entries described there.
   The ACL half was established on a macOS host: with only a `search` entry
   the connect still failed `EACCES`, and with the inheriting `write` entry a
   freshly created socket connected successfully. Still unverified: whether
   that bind grant is what the original `listen EPERM` needed
   (`nono why --unix-socket <path> --socket-op bind` reports macOS socket
   binds as unrestricted under nono 0.82.0's default policy), and whether the
   app's own callback works end to end from the user's GUI session — that part
   is only covered by the manual checklist below. `tmpdir()` for the sandboxed
   process is `/tmp` because `TMPDIR` is not in the profile's
   `environment.allow_vars` (`work-profile` pins the shared base's list and
   the work persona's additions exactly, which is what keeps `TMPDIR` out).
4. **Signature survival.** The app bundle is copied through the Nix store and
   into `PI_CODING_AGENT_DIR`; if the copy or any store rewriting disturbs
   the bundle, Gatekeeper refuses it and TCC grants tied to the old signature
   stop applying.
5. **Speech output through the helper.** A reply's audio is produced by the
   pinned `picrophone` binary run by the host helper as you (the sandboxed
   synth produced no sound while both `tts say` and `tts av` exited 0). That
   the helper runs it, streams the text on stdin and reports the real status is
   pinned by its own tests and the extension's, but whether audio actually
   reaches the speakers this way has not been exercised on hardware.
6. **Wake detection while we speak.** The transcript captured over our own
   playback is our echo mixed with the user, so the wake phrase is accepted
   anywhere in it and the words after it are taken as the new utterance. Nobody
   has measured how often that fires on a false positive (our own reply saying
   the phrase) or loses the start of the user's sentence. Nothing here depends
   on it for safety: a bare `stop`/`cancel`, `/voice` off and `/mute` all work
   without it, and the wake gate applies only to spoken utterances — never to a
   typed message or a slash command.
7. **Resource cleanup.** The microphone is held by the app, not by `pi`. If a
   session dies mid-recording, or you change `--name` with a recording open,
   quit the helper (`osascript -e 'quit app "Picrophone"'`) and remove any
   stale socket left under the payload's `tmpdir()/picrophone` before
   retrying, or the next launch may talk to a dead app. Errors inside a
   `/voice` turn surface as pi command/tool errors in the transcript rather
   than being swallowed — that is the intended visibility, and what to
   capture in a report.

### Manual macOS validation checklist

Run these in order and record the outcome of each:

1. `nix run .#start-agent -- --voice` (work persona) — the opt-in is required
   for voice, see "What this stack does" above — then
   `ls -ld /tmp/picrophone` → the directory exists, is owned by `pi`, mode
   `0700`; `ls -le /tmp/picrophone` → exactly two ACL entries for you
   (`allow search` and `allow write,file_inherit,only_inherit`).
2. `/voice` → the command exists and reports its (off) state.
3. `/voice` again → auto mode, and Picrophone.app is running
   (`pgrep -fl Picrophone`). While a recording is open, `ls -l /tmp/picrophone`
   should show the live `stt-*.sock` — if it never appears, the bind grant is
   not what the extension needs and the transcript will report the error.
4. Grant microphone and Speech Recognition when prompted, then say
   "Jarvis, what time is it" → the wake phrase is stripped, `what time is it`
   is sent, and the reply is spoken by `com.apple.voice.compact.en-GB.Daniel`
   (the default voice) at 1.3 times that voice's default rate.
   `/wake` reports `jarvis`; say "what time is it" on its own from a cold start →
   nothing is sent, but the same words said within a minute of the reply
   finishing are sent with no wake phrase.
5. While the reply is speaking, say "stop" (or "Jarvis, stop") → the playback
   is cut. Say a bare "mute", then "unmute" → dictation pauses and resumes
   without leaving voice mode.
6. Start a turn that takes more than two seconds ("Jarvis, read the file and
   summarise it") → one short acknowledgment is spoken, once, and the reply
   takes over from it.
7. `ls ~/Library/Caches/picrophone` → the WhisperKit model is cached there
   after the first successful transcription.
8. End the session, then confirm no `Picrophone` process survives and no
   socket is left behind.
9. Relaunch and repeat step 3 → the app starts without re-prompting for
   permissions and without re-downloading the model.

## Agent skills (build-time, pinned)

Like extensions (`extra-extensions.nix`, `extensions/README.md`), skills
are **build-time flake inputs**, not something `pi` fetches or installs
at runtime. `extra-skills.nix` pulls in a curated set of third-party
[SKILL.md](https://github.com/Kyure-A/agent-skills-nix)-style skill
directories, pinned by `flake.lock` like any other input; `start-agent.sh`
builds `pi-extra-skills` and copies it into each run's
`PI_CODING_AGENT_DIR/skills/` at launch.

Selection/filtering of which skills from each source actually ship is
done with [Kyure-A/agent-skills-nix](https://github.com/Kyure-A/agent-skills-nix)'s
**library only** (`lib.agent-skills`: `discoverCatalog` / `allowlistFor` /
`selectSkills` / `mkBundle`) — its home-manager module and install apps
are deliberately unused, since this stack has no persistent `$HOME` for
home-manager to manage and nothing here should run an installer at build
time.

**Lazy loading**: `pi` only puts each skill's name + description in the
system prompt (~100 tokens each); the full `SKILL.md` body is read on
demand when the skill is actually invoked. This is why the enabled list
in `extra-skills.nix` is a deliberately curated subset rather than
everything a source offers — every extra enabled skill is a permanent
system-prompt cost even if it's never used.

**Adding a skill**:

1. Add a `flake = false` input for its source repo to `flake.nix` (pinned
   by `flake.lock` after running `nix flake lock`), and thread it into
   `extra-skills.nix`'s inputs.
2. Add a `sources.<name>` entry in `extra-skills.nix` (`path`, optionally
   `subdir`) and add the skill's id to the `enable` list — or, if the
   source doesn't fit `agent-skills-nix`'s discovery (e.g. a repo with
   `SKILL.md` at its root instead of nested under a scanned subdir), copy
   it by hand with a small `pkgs.runCommand`, as `extra-skills.nix` does
   for `kubernetes-skill`. Either way, the final directory name inside
   the bundle **must** equal the skill's `SKILL.md` frontmatter `name` —
   `pi` warns on a mismatch.
3. Set its permission: add it to `permission.skill` in
   `personas/work/agent/extensions/pi-permission-system/config.json` (shared
   planner+implementer policy) and/or to the `skill:` block in
   `personas/work/agent/agents/IMPLEMENT.md`'s frontmatter (implementer-only).
4. Before enabling anything, read its `SKILL.md` and any bundled
   scripts/assets for anything malicious or that needs a tool not
   already provisioned.

## The actual security boundary

Pi's own permission prompts
(`personas/work/agent/extensions/pi-permission-system/config.json`) are a
habit-forming guardrail, not the boundary. The real boundary is nono
(Landlock/Seatbelt) plus the untrusted `pi` user — see IMPLEMENTERS.md's
"Threat model" section for the full writeup. None of this defends
against a fully malicious actor with local code execution already on the
host — it contains "agent did something dumb or was manipulated," which
is the actual risk this stack is built for.
