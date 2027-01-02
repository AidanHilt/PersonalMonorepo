# Pi Sandbox Stack (nono)

A Nix-built sandbox for running the [Pi coding agent](https://github.com/earendil-works/pi)
against real projects, isolated by [nono](https://github.com/nolabs-ai/nono)
(Landlock on Linux, Seatbelt on macOS) rather than a container boundary. This
README is the "how do I run it" summary; [IMPLEMENTERS.md](IMPLEMENTERS.md) is
the design and threat-model writeup.

## The actual security boundary

Pi's own permission prompts
(`personas/work/agent/extensions/pi-permission-system/config.json`) are a
habit-forming guardrail, not the boundary. The real boundary is nono
(Landlock/Seatbelt) plus the untrusted `pi` user: the session runs as `pi`, each
project reaches it only through an explicit ACL grant, and a host that is not on
the profile's static allow-list needs an approval answered on the host. None of
this defends against an actor who already has local code execution on the
machine — it contains "the agent did something dumb or was manipulated", which
is the risk this stack is built for. See IMPLEMENTERS.md's "Threat model".

## Quickstart

```sh
nix run .#start-agent     # from this directory: one nono-sandboxed pi session
start-agent               # the same launch through nix/scripts' host wrapper
```

`.#start-agent` resolves inside `nix/agentic-ai-stack` only, so name the flake
explicitly when launching from a project checkout:

```sh
nix run "$PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack#start-agent"
```

The `nix/scripts` `start-agent` wrapper delegates to exactly that app, so either
route applies the same per-persona launch settings. Every script has a full
`--help`.

Wrappers for a running session (`<name>` may be omitted when exactly one main
session is live):

```sh
nix run .#ps                 # list live sessions
nix run .#attach -- <name>   # attach to pi's TUI (detached runs only)
nix run .#shell  -- <name>   # a separate interactive shell into the same run
nix run .#stop   -- <name>   # stop a run and release its live shares
```

`--dry-run` prints the resolved command, the secret NAMES (values redacted) and
the live-share/ACL actions without running anything.

## Layout

```
flake.nix               # packages: nono, pi-coding-agent, pi-extra-extensions,
                         # pi-extra-skills, approval-helper; apps: start-agent,
                         # attach, ps, stop, shell, gen-kubeconfig,
                         # update-pi-extensions
approval-helper/         # host-side Go process for nono's approval protocol
personas/                # one directory per persona, plus the shared one
  README.md              # the convention: what makes a directory a persona
  shared/common.base.json # flake-owned nono base every persona extends
  shared/web-search.json  # web-search config shared by every persona
  work/, dm/             # the two personas: profile.base.json, runtime.json,
                         # launch.json, agent/ (the pi config tree, a 1:1 mirror
                         # of PI_CODING_AGENT_DIR, layered at launch)
scripts/                 # start-agent.sh, attach.sh, ps.sh, stop.sh, shell.sh,
                         # gen-profile.sh, gen-kubeconfig.sh,
                         # update-pi-extensions.sh, lib-common.sh, libs/
                         # (the assemble-at-build-time shell libraries)
extensions/, extra-extensions.nix   # pre-built npm/git extension pipeline
extra-skills.nix         # build-time pinned agent skills bundle
```

Both bundles are built once and laid into every persona's agent dir; a launch
only ever resolves stack-owned files from the flake instance the apps were built
from.

## Personas

A persona is one complete configuration over one shared runtime — same flake,
same `pi`/`nono` builds, same extension and skill bundle, one optional shared
OAuth store — carrying its own nono profile, its own pi agent config tree, its
own persistent agent dir under `/var/lib/pi/.pi/agent-<name>`, and its own
launcher runtime and launch settings, all in one directory under `personas/`.
The directories are DISCOVERED, never listed: `--profile <name>` derives
everything from the name, every valid persona launches, and a broken one fails
the launch rather than being skipped. What differs is the persona's
`runtime.json` (git identity, Go toolchain, mediated `nix`, OAuth store) and the
grants in its profile; [personas/README.md](personas/README.md) has the field
table, the defaults and the validation rules.

Two ship today: [work](personas/work/README.md), the default coding persona,
with the Nix daemon, the mediated `nix` command, GitHub/Go egress and the
plan/dispatch/validate workflow; and [dm](personas/dm/README.md), a Pathfinder
2e planning assistant whose workdir is a campaign folder, with no build tooling,
no cluster access and only its PF2 reference sites added to the allow-list. Both
profiles extend the flake-owned shared base
(`personas/shared/common.base.json`, installed beside each generated launch
profile as `pi-sandbox-common.json`), which holds everything they have in
common, so a grant added there widens BOTH personas. The `work-profile`,
`dm-profile` and `profile-inheritance` checks pin the resolved split.

```sh
start-agent --profile dm   # campaign folder: ~/Documents/Campaigns, created if missing
start-agent --profile dm --workdir ~/Documents/RiseOfTheRunelords
```

A caller `--workdir` overrides a persona's default and is never created.

## Giving `pi` something to work on

Your working directory and every `--add`/`--clone` extra are shared **live and
read-write at their real host path** — never copied — via ACLs plus a traverse
grant on the parent directories that need one:

```sh
# Your cwd becomes the session's workdir
cd ~/code/my-project && start-agent

# Existing paths, each shared live (repeatable), and a clone made on the HOST
start-agent --add ~/code/my-project --add ~/notes/todo.md
start-agent --clone git@github.com:me/my-project.git

# The same launch without the wrapper, from anywhere
nix run "$PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack#start-agent" -- --add ~/code/my-project
```

A path is refused outright — before anything is granted, for any of the paths
involved — if it is `/`, your entire `$HOME`, or not owned by you, and a parent
directory `pi` cannot traverse that you do not own fails the share rather than
being widened with `sudo`. At shutdown — the launcher's own exit, the detached
wrapper, or `nix run .#stop` — `pi`'s leftover file ownership is normalized back
to you and the ACL entries are removed, which needs an interactive `sudo` prompt
(a path another live session still shares is skipped with a logged note). After
a crash, `nix run .#stop -- <name>` finishes that teardown. A shared git
repository is also registered as a `safe.directory` and your effective author
identity is forwarded, both through `GIT_CONFIG_*` environment variables rather
than a written `.gitconfig`.

## The workflow this is designed around

This stack is one piece of a plan/dispatch/validate workflow, not just a place
to run `pi` interactively:

1. The read-only planning agent (this sandbox) turns a request into a concrete
   plan. Any tool the plan's validation needs must be added to `nix/mono-flake`
   and the host rebuilt — there is no runtime package-install path here.
2. The planning agent writes the plan with `agent-plan-create` and dispatches an
   `IMPLEMENT-<n>` subagent with a short prompt pointing at the plan file. The
   subagent works in an isolated git worktree and validates its own work with
   `agent-validate`.
3. `agent-stage` squash-stages the validated branch onto the current branch
   WITHOUT committing, and `--slot <n>` frees that dispatch's agent definition
   and plan file.
4. You review the staged diff and commit it yourself (`kommit`).

See [personas/work/agent/README.md](personas/work/agent/README.md) and
`personas/work/agent/AGENTS.md` (layered onto every run) for the mechanics.

## Host command handoff (`agent-command-suggest` / `agent-command-run`)

Work that belongs outside the sandbox — an ssh to a homelab host, a rebuild, a
`git` command the session denies — goes through a reviewable handoff rather than
copy-pasted shell:

1. The session writes the commands with
   `agent-command-suggest --description "<one line>" --body "<script>"`, which
   only creates `/tmp/pi-agent-commands/<NNN>-<slug>.sh` (mode `0755`, lowest
   free number) and runs nothing.
2. You run `agent-command-run <NNN>`; it prints the complete script and asks for
   confirmation before executing it.
3. The session reads `/tmp/pi-agent-commands/<NNN>-<slug>.out` (mode `0644`),
   which ends with an `EXIT STATUS: <code>` line.

The trust model is SUGGEST → REVIEW → EXECUTE: nothing an agent writes reaches
the host unread.

## Message inbox (`/tmp/pi-agent-messages`)

The reverse direction needs no command: a producer in the `pi` group writes a
hidden file and renames it to a non-hidden header under
`/tmp/pi-agent-messages`, and the main session of a work run delivers it as a
`message-inbox` custom message (header, body, path), labelled as written by a
`pi`-group producer and never as your instruction. Delivery is best-effort, not
a queue: the file is removed once handed to `pi`, nothing missed while no
session runs is replayed beyond a start-up scan, subagent children never watch
(so they cannot race the main session), and two main sessions can both receive
the same file. The directory is validated rather than trusted — owned by the
session's own uid, group `pi`, `rwx` for owner and group, nothing for others —
and one that fails is corrected only when the session owns it and it is empty,
otherwise refused and reported. The group check needs the sandbox account to
be a member of `pi` itself, which the mono-flake's `pi` user role declares
explicitly: the observed macOS sandbox account has primary group `staff`
and does not otherwise belong to `pi`. A host rebuild applies the membership and only a
session started afterwards inherits it. The fix for a refusal is
`sudo rm -rf /tmp/pi-agent-messages` and letting the next session create it;
never `chown`/`chmod` one by hand.

## Models and providers

Each persona's `agent/settings.json` picks the default provider and model plus
`enabledModels` (startup selection and `/model` cycling), and `agent/models.json`
in the same tree adds custom OpenAI-compatible providers. The persona READMEs
say what each ships: [work](personas/work/README.md),
[dm](personas/dm/README.md).

The work persona starts on the `codex-failover/auto` virtual model, registered
by the local extension `personas/work/agent/extensions/codex-failover-router/`
(auto-discovered from the agent dir, so no settings entry). It is routing, not a
provider: each turn goes to the primary model, and while that provider reports
its usage window exhausted every request in the window — continuation and
tool-follow-up turns included — goes to the fallback with no contact with the
primary endpoint. The window opens on the retry that follows a usage-limit
response — the provider's `ChatGPT usage limit ...` and `The usage limit has been
reached` messages alike, never a generic rate-limit error — and lasts as long as
the provider states. While the window is open a `fallback <model> until <time>`
status entry names the fallback and when the window refills. The first user turn
after the window closes probes the primary exactly once, so there is at most one
failed probe per window. A side without credentials stops being a candidate, so
the router runs primary-only or fallback-only instead of failing.

## Credentials / secrets

`start-agent.sh` never decrypts anything and never passes a retrieved value
through argv: a secret reaches `pi` as an environment variable, from the
persona's own `launch.json` `secrets` entries (retrieved on the host from
exactly one of two pinned sources — KeePass through `keepass-retrieve-secret`,
or `cat` on a host-readable file), from a repeatable
`--secret NAME=VALUE` flag, or from a `PI_SANDBOX__SECRET__<NAME>` host variable.
A caller `--secret` wins per NAME, the prefix is stripped before export so the
session sees the bare name, and each NAME is allow-listed into that launch's
generated profile so nono's environment filter keeps it. Prefer the environment
routes over `--secret NAME=VALUE`: the value is in the launcher's own argv and
in your shell history (it is not passed on to `nono`/`pi`, and `--dry-run` shows
names only). A retrieval tool's stderr lands in a private mode-`0600`
`/tmp/start-agent-secret-<NAME>-XXXXXX` file that is kept after success and
failure alike — its path, never its contents, is reported, and it may hold
sensitive host detail, so delete it afterwards. OAuth login is `pi`'s own
`/login` once inside the session; `auth.json` then persists in that persona's
agent dir, or, for a persona whose runtime settings say `"auth": "shared"`, in
the one shared store at `/var/lib/pi/.pi/auth.json`. The schema, the two
permitted sources and the caller precedence are in
[personas/README.md](personas/README.md).

## Approvals over SSH / headless hosts

`start-agent.sh` starts a host-side `approval-helper` that pops a dialog (or a
tmux command prompt) for every host not on the profile's static allow-list, and
`--ui auto` never silently falls back to denying: a desktop `kdialog` is used
only with `DISPLAY`/`WAYLAND_DISPLAY` set outside an SSH session, a tmux prompt
only when `$TMUX` is already set, and with neither the helper refuses to start
with an actionable error (macOS uses an `osascript` dialog). So over SSH, start
tmux first and launch from inside it — the helper prompts for up to 55s, below
the profile's 60s webhook timeout, and a session-scoped grant from one answer is
never persisted across launches. Metadata and link-local hosts are denied
outright, without ever asking the helper. In `--detached` mode the helper runs
as you, so it inherits `$TMUX`, and its log file under `$TMPDIR` (or `/tmp`) —
printed alongside `supervisor.log` — is where to look when approvals do not
appear.

## Kubernetes access

`cluster-setup`/`cluster-teardown` (`nix/mono-flake`) create and destroy a local
`kind` dev cluster explicitly named `qa-cluster`, rename kind's
`kind-qa-cluster` kubeconfig entries to the bare cluster name, and (re)write the
sandbox's RBAC-scoped kubeconfig for it with
`gen-kubeconfig` — one read-only ServiceAccount, per-cluster files plus a merged
view, under `${PI_SANDBOX__KUBECONFIG_DIR:-~/.config/pi-sandbox/kubeconfigs}`
(the work persona's `launch.json` grants that directory and sets `KUBECONFIG` to
the merged file, so a regeneration propagates into a running session):

```sh
nix run "$PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack#gen-kubeconfig" -- qa-cluster --yes
```

The clusters differ only in where their credentials come from.
`staging-cluster-setup` runs the same app against the RKE2 staging cluster after
its node reports `Ready`, adding `--kubeconfig-file` (the root-only admin
kubeconfig names `127.0.0.1:6443`) and `--server https://big-boi-desktop.lan:6443`
(a LAN address whose names the staging-rke2 module's SANs cover); nothing
outside `$PI_SANDBOX__KUBECONFIG_DIR` is written, and the file it holds carries
only the scoped ServiceAccount token. Inside the sandbox select a cluster with
`kubectl --context pi-sandbox-agent@<context>`; the API port needs the work
persona's `network.open_port: [6443]` granted against kind's pinned loopback API
server, while DM has neither the port nor any cluster access. Token refresh is
re-running `gen-kubeconfig` (the scoped token lasts 1h), widening RBAC means
editing the Role deliberately, and the permission extension's `deny` rules on
`kubectl apply`/`delete`/`exec` are defense in depth on top of deny-by-default
RBAC, not a replacement for it.

### Sandbox kubeconfig layout (multi-cluster)

- `kubeconfig-<context>.yaml` — that cluster's scoped credentials; a second
  cluster adds to the view instead of replacing the first.
- `agent-kubeconfig.yaml` — the flattened view over every `kubeconfig-*.yaml`,
  rebuilt per `gen-kubeconfig` run with `current-context` set to the cluster that
  run just generated. This is the file the sandbox's `kubectl` reads.
- `kubeconfig-legacy-migrated.yaml` — a one-time seed from the old single-file
  path, left untouched at its original location.

## Voice input (`/voice`, macOS trial)

Voice input comes from [picrophone](https://github.com/zenyui/picrophone), pinned
as an npm extension and built into the shared bundle. It is a **trial**: macOS
13+ only, unverified on hardware, Linux has no implementation at all (the
extension is omitted there, so `/voice` does not exist). It is opt-in per launch
with `--voice` — refused on any other OS, refused with `--detached`, never
carried by `nix run .#shell` — and `/voice` cycles through off (the startup
state), auto (record until you pause, send the transcript, speak the reply) and
push-to-talk (hold to record; the transcript is left in the editor unsent), with
WhisperKit's `base` model inside **Picrophone.app** and `AVSpeechSynthesizer` for
speech.

`PI_CODING_AGENT_DIR/picrophone.json` (`/var/lib/pi/.pi/agent-work/picrophone.json`
for work) is seeded on the first `/voice`; every section is optional and absent
ones keep these defaults:

```json
{
  "tts": { "system": { "voice": "com.apple.voice.compact.en-GB.Daniel", "rate": 1.3 } },
  "wake": { "phrases": ["jarvis"] }
}
```

- `wake.phrases` — a fresh utterance must open with one of them; the words after
  it are the request, and a phrase alone only plays an earcon. `/wake` shows
  them, `/wake hey jarvis, computer` sets them for the session, `/wake reset`
  returns to the file, and the file is re-read per utterance.
- `tts.system.voice`/`rate` — the AVSpeech voice id and a rate factor between
  `0.5` and `2.0` (default `1.3`) for this session's synth, read when voice mode
  starts (so `/voice` off and on again applies a change). Audition voices first
  on the host, where `--rate` is the engine's own unit rather than this factor:
  `"$BIN" voices` lists ids and `"$BIN" tts --voice <id> --rate 0.65 <<< text`
  speaks, with `$BIN` at
  `/var/lib/pi/.pi/agent-work/extensions/node_modules/picrophone-darwin/bin/picrophone`.
- A follow-up needs no wake phrase for one minute after a reply finishes
  playing, and the bare `stop`/`cancel`/`wait`/`mute`/`unmute` never need one.
  Saying the wake phrase, or `stop`, while a reply is playing cuts the speech
  and the turn short as soon as it is recognised — the phrase never waits for
  the utterance to end, and the words after it are still sent as the request —
  and starts that minute, so the request that follows needs no wake phrase
  either.

The app is started by a host-side `voice-launch-helper` run as **you**, never by
the sandbox, so macOS shows the Microphone and Speech Recognition prompts for
Picrophone.app on first launch (they follow its signature, so a version bump can
re-prompt) and the WhisperKit model downloads into `~/Library/Caches/picrophone`
on the first utterance.

A voice launch keeps one narrow grant and nothing else. `pi` binds its socket
under `/tmp/picrophone`, which the launcher creates `pi`-owned mode `0700` and
the shared base allows `unix_socket_dir_bind` on (macOS only, direct children,
non-recursive); a `--voice` launch adds exactly two **persistent** ACL entries
for you there — `search` on the directory plus `write,file_inherit,only_inherit`
on the sockets created in it — because the app connects from outside the sandbox,
and that encodes the trust that you are as trusted as `pi` for a socket with no
authentication of its own. The helper's own socket is `0600` in a `0700`
directory with two matching ACL entries for `pi` and a per-session token
(`PI_VOICE_LAUNCH_SOCKET`/`PI_VOICE_LAUNCH_TOKEN`); the profile grants connect on
exactly that socket, and the helper takes one bounded JSON request per
connection, runs `/usr/bin/open` on the pinned app bundle with an argv it builds
itself, and plays replies through the same binary with the text on stdin.

`/voice` reports failures instead of hanging, naming the reason:

- `failed to launch Picrophone.app (the voice launch helper refused …)` — the
  helper rejected the request (bad token, a socket that is not this session's,
  an option outside picrophone's list); `could not start the launch: …` and
  `could not reach the voice launch helper: …` mean there was nothing to ask
  (usually a session without `--voice`) or nothing accepted on its socket.
- `nothing connected within 30s` — the app was launched but never dialled back
  (a TCC prompt nobody saw, a Gatekeeper refusal, an unreachable socket).
- `picrophone tts (av) exited with status 1` / `was killed by SIGSEGV` /
  `produced no completion within 15s` / `was cancelled: the client closed the
  connection` — playback failed, died, hit its length-scaled cap (`15s` to
  `120s`), or was cut by a barge-in, `/voice` off or a dead session.

`picrophone: failed to read version; rebuild the binary.` means the deployed
files lost their executable bit; a relaunch repairs it. Check the modes with
`ls -l /var/lib/pi/.pi/agent-work/extensions/node_modules/picrophone-darwin/bin/`,
and after a session dies mid-recording quit the app
(`osascript -e 'quit app "Picrophone"'`) and clear stale sockets under
`/tmp/picrophone` before retrying. `/tmp/picrophone-ext.log` keeps a trace of
launches and each playback child's exit status — never the spoken text.

## Sound alerts (`sound_play system-ping`)

The pinned `@john95ac/pi-sound-notify-custom` extension keeps its upstream
behaviour for everything except the one reserved `sound_play` file name
`system-ping`, which raises a FIXED alert instead of playing a file from the
sound directory:

- macOS: through the host-side `sound-alert-helper`, run as **you**. It takes
  one bounded, token-authenticated request on a per-session socket and runs the
  fixed `/usr/bin/afplay` once per sound of the fixed built-in sequence
  `/System/Library/Sounds/Ping.aiff`, `/System/Library/Sounds/Submarine.aiff`,
  `/System/Library/Sounds/Submarine.aiff`, in that order, waiting for each to
  finish and stopping at the first one that fails. No filename, executable,
  argument or text can travel, so the alert cannot be turned into arbitrary
  playback.
- Linux: the terminal bell, rung only when the request comes from an
  interactive terminal; otherwise `system-ping` reports unavailable. Nothing is
  written into a piped or redirected output.
- Anywhere else: unavailable. There is no fallback to audio from inside the
  sandbox — a sandboxed `afplay` is silent as `pi`.

`sound_play system-ping` reports what was ASKED for, never that you heard it:
`requested the fixed system alert -- the host helper returned success, which
says nothing about whether it was audible`.

Automatic event sounds are off by default. The launcher writes
`/var/lib/pi/.pi/agent/sound/sounds.json` as `{"enabled": true,
"album_visible": false, "events": {}}` — but only when that file does not
exist. An existing file is never rewritten, so a configuration you left there
(or the album the upstream package's own `postinstall` copies on a hand-managed
install) still decides which events play. Everything else upstream does is
unchanged: the other `sound_play` values, `sound_list`, `sound_config`,
`sound_album_select`, the `/sound-*` commands and all 29 event hooks. The
extension reads that one fixed path (the `pi` account's home) rather than
`PI_CODING_AGENT_DIR`, so all personas share one sound configuration, and
editing it takes effect on the next event.

Two limits worth knowing. The token authenticates a REQUEST, not a process:
anything else running as `pi` reads the same environment and could raise the
alert itself. And the grant is exactly one socket — the helper's `0700`
directory and `0600` socket carry two ACL entries for `pi` (`search` on the
directory, `write` on the socket), and the generated profile adds connect on
that one path, nothing wider. A `nix run .#shell` session starts no helper, so
`sound_play system-ping` reports unavailable there.

**Not verified on hardware.** To accept it by hand on a macOS host:

1. `nix run .#start-agent -- --profile work`, then have the session run
   `sound_play system-ping` — you should hear Ping, then Submarine twice, and
   the session should stay responsive (the helper waits for playback; the tool
   does not block the turn on it).
2. `sound_play` with an ordinary file name, `sound_list`, `sound_config`
   (`show`) and `/sound-help` still behave exactly as upstream.
3. `sound_config show` reports `"events": {}` before you configure anything,
   and a `sounds.json` you edit yourself keeps winning across relaunches.
4. `ps -o user,command -p <helper pid>` shows the helper running as **you** for
   the session's lifetime, and it is gone once the session exits; the socket
   directory under `/tmp/pi-sound-*` is gone with it.
5. On a Linux host: the same request in an interactive terminal rings the bell,
   and with stdout piped it reports unavailable instead.

## Agent skills (build-time, pinned)

Like extensions, skills are **build-time flake inputs**: `extra-skills.nix`
pulls a curated set of third-party
[SKILL.md](https://github.com/Kyure-A/agent-skills-nix)-style skill directories,
pinned by `flake.lock`, selected with that project's library (`discoverCatalog`,
`allowlistFor`, `selectSkills`, `mkBundle`) and copied into each run's
`PI_CODING_AGENT_DIR/skills/`. Only a skill's name and description sit in the
system prompt (~100 tokens each) and the body is read on demand, which is why
the enabled list stays a deliberately curated subset.

Adding one:

1. Add a `flake = false` input for its source repo to `flake.nix` and thread it
   into `extra-skills.nix`.
2. Add a `sources.<name>` entry plus the skill id in `enable` — or copy it by
   hand with a small `pkgs.runCommand` when the source does not fit the
   discovery layout. The bundle directory name must equal the skill's `SKILL.md`
   frontmatter `name`.
3. After reading its `SKILL.md` and any bundled scripts for anything malicious
   or needing a tool that is not provisioned, add its permission to
   `personas/work/agent/extensions/pi-permission-system/config.json` and/or to
   the `skill:` block in `personas/work/agent/agents/IMPLEMENT.md`.
