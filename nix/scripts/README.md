# nix/scripts

A flake of shared bash and Go utility scripts, auto-discovered from
`scripts/<name>/` (a standalone script/lib/function) or
`scripts/<group>/<name>/` (a script/lib/function that's a member of a
prefix group, e.g. `scripts/vault/vault-initialize/`). Grouping is one
level deep only; shared libs that aren't a prefix match for any group
live in `scripts/libs/`.

## Kinds of scripts

Each script directory is classified by the files it contains:

- **Shell script** (`run.sh`) — built as a standalone package with
  `writeShellApplication` (shellcheck-clean at build time).
- **Shell library** (`lib.sh`) — not packaged on its own; a script opts
  into it with a whole-line `#include <name>` directive, and its
  contents get inlined into that script at build time. Includes are
  transitive: a lib may itself `#include` other libs, so a caller only
  needs to include what it calls directly.
- **Shell source function** (`source.sh`) — a shell function meant to be
  sourced into interactive shells (e.g. `cd`-like helpers), rather than
  run as a standalone command.
- **Go package** (`go.mod`) — built as a standalone package with
  `buildGoModule`.

## Using a script

Via the overlay, scripts are exposed under `pkgs.ahilt-scripts.<name>`
(e.g. `pkgs.ahilt-scripts.my-script`). Groups that contain at least one
runnable script are also exposed as a bundle, e.g.
`pkgs.ahilt-scripts.vault` (every `vault-*` script).

You can also work with a script directly from this flake:

```sh
nix build .#<name>      # build it
nix run .#<name> -- ... # run it
nix develop .#<name>    # a devShell with just that script on PATH
nix develop             # the default devShell, with every script on PATH
                         # plus go, shellcheck and nix-update
```

Groups work the same way for `build`/`develop`, e.g. `nix build .#vault`
or `nix develop .#vault` for a devShell with every `vault-*` script on
`PATH`. Group bundles are plain `symlinkJoin`s, not apps, so `nix run
.#<group>` does **not** work — use `nix shell .#<group>` or
`nix develop .#<group>` to get a group's scripts onto `PATH`.

Source functions are also available via `interactiveShellInit`, for
shells that want every `source.sh` function sourced automatically.

Most scripts are self-contained and work anywhere the flake's shells are
used. Per-script documentation is optional: a script may have its own
`README.md` alongside its `run.sh`/`source.sh`/`go.mod`, and any script
that only works in a specific environment (e.g. the agent sandbox, a
NixOS host) documents that constraint in its own `README.md` — check
there before relying on a script outside the obvious context.

## Clearing a Kubernetes namespace

`kubernetes-clear-namespace` (group `kubernetes`) deletes every deletable
resource in one namespace:

```sh
kubernetes-clear-namespace my-namespace
```

It is DESTRUCTIVE and irreversible: the namespace's workloads, Services,
PersistentVolumeClaims and the data behind them, Secrets and ConfigMaps are all
deleted, and nothing puts them back. The namespace object itself is kept, so the
name stays reserved for the next GitOps sync.

The run always targets the kubectl context that is current when it starts. It
prints that context and the namespace, requires an interactive `y`/`yes`
confirmation, and then pins the confirmed context on every API call, so a
context switch during the run cannot redirect the deletions at another cluster.
It fails closed — nothing deleted — on an absent or empty context, end of input
or a refusal, a namespace the cluster will not answer for, or a failed resource
discovery. A deletion that fails is reported per resource type and the remaining
types are still attempted; the run then exits non-zero.

Hosts reach it through this flake only (`nix run .#kubernetes-clear-namespace`)
until two things land in `nix/mono-flake`: the standalone `clear-namespace` that
its `modules/roles/universal/kubernetes-admin.nix` carries is removed in favour
of installing this package, and the flake's `scripts` input is bumped to a
revision that contains it. That pin bump is required — a pin predating this
package still evaluates cleanly and fails only when a host is built.

`KUBERNETES_CLEAR_NAMESPACE_KUBECTL` points every call at a different kubectl
binary. It exists so the script's own test harness can run without a cluster;
it is not a supported runtime knob.

## A throwaway macOS test VM

`utm-macos-test` (group `utm`) manages the disposable macOS VM that the Darwin
bootstrap test runs in, on Apple Silicon hosts only:

```sh
utm-macos-test create-template --ipsw-path ~/Downloads/UniversalMac.ipsw
utm-macos-test mark-prepared
utm-macos-test create-vm        # the disposable test VM
utm-macos-test start-vm         # boot it
utm-macos-test vm-ip            # print the address UTM reports for it
utm-macos-test recreate         # destroy + recreate it, one confirmation
utm-macos-test destroy
```

The template is built from an IPSW you already have on disk — nothing here
downloads one — and installed through UTM's Apple virtualization backend, which
needs UTM 5 or newer for the creation and install commands; managing VMs the
script already recorded keeps working on an older UTM. You then finish Setup
Assistant by hand, create a clean local user named `test` with automatic login,
enable Remote Login, authorize this repository's two admin public keys
(`aidan@hyperion` and `aidan@big-boi-desktop`) for that user, install nothing in
the guest, shut it down, and run `mark-prepared`; that manual baseline is the
whole point, so the steps are never automated. Public keys only: no private key
reaches the guest, and the guest gets no Nix, no Homebrew and no repository
checkout, because the bootstrap is the test's job, not this script's.

`start-vm` and `vm-ip` are the interface the bootstrap orchestration uses: the
first boots the recorded test VM and waits for UTM to report it started, the
second prints the IPv4 address UTM reports and nothing else, so a caller can
capture it. `vm-ip` refuses a VM UTM does not report as started, and reports
"no address yet" or "this UTM cannot be queried" rather than guessing an
address or weakening SSH host verification.

Each VM the script creates is recorded by UTM id and name in
`${XDG_STATE_HOME:-$HOME/.local/state}/utm-macos-test/state`. `destroy` and
`recreate` print their target and require an interactive confirmation, stop a
running test VM and verify it stopped before deleting, and refuse on a
missing, renamed or ambiguous target rather than deleting an unknown VM. The
template is never a delete target, and nothing is started or queried through a
record whose id and name no longer match. See
[the script's README](scripts/utm/utm-macos-test/README.md) for the UTM
version and scripting caveats (including that the UTM 5 payloads are not yet
acceptance-tested on a real UTM 5 host), this state's recovery story, and its
harness.

## Completion notifications

`kommit` (`scripts/kommit`, the conventional-commit wrapper) publishes one
completion message per run into the Pi message inbox
(`/tmp/pi-agent-messages`), the directory the Pi extension watches: the file
name is the message header, naming the run's exit status and its UTC completion
time (`kommit-complete-exit-<status>-<YYYY-MM-DDTHH-MM-SSZ>`) so consecutive
runs never share a name, and the contents say whether the run committed and
what the post-commit push did, plus a failure summary built only from fixed
labels (the failing stage, its exit status when known, and the hook IDs
`detect-secrets`/`sync-pi-extensions` when one of those rejected the commit).
Full output stays on the terminal. The inbox belongs to the extension, so a
missing or unwritable one only produces a warning and never changes kommit's
own exit status or output; `--silent` suppresses the message. See
[IMPLEMENTERS.md](IMPLEMENTERS.md) for what a message may and may not claim.

## Launching the pi agent sandbox

`start-agent` (`scripts/start-agent`) is the one host wrapper for launching the
Pi agent sandbox (`nix/agentic-ai-stack`) — it replaced the separate
`start-pi-agent` (work) and `start-dm-agent` (Pathfinder 2e) wrappers:

```sh
start-agent                        # the work (coding) persona, default flags
start-agent --profile dm           # the Pathfinder 2e persona, campaign workdir
start-agent --profile dm --workdir ~/Documents/RiseOfTheRunelords
start-agent --dry-run              # anything else forwards to the stack launcher
```

The wrapper is a THIN DELEGATION to
`nix run $PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack#start-agent`: it adds
no flags, no defaults and does no secret handling of its own, so it needs only
`PERSONAL_MONOREPO_LOCATION` and `nix`. Everything a launch does is the stack
launcher's:

- `--profile` (default `work`) selects the persona whose
  `launch.json` (`nix/agentic-ai-stack/personas/<name>/launch.json`) supplies
  the default launcher arguments, the optional default workdir (created only
  when the persona asks) and the secrets to retrieve.
- Secrets come from exactly one of two pinned sources — KeePass via
  `keepass-retrieve-secret`, or `cat` on a host-readable file (the
  agenix-decrypted `llama-server-key` today) — and are delivered to the session
  as `PI_SANDBOX__SECRET__<NAME>` environment variables, never on any command
  line. A retrieval tool's own stderr is kept out of the launch output: it goes
  to a private `0600` file under a fixed `/tmp`
  (`start-agent-secret-<NAME>-XXXXXX`), kept after success and after failure
  alike, its contents never printed and nothing sweeping it later.
- Explicit caller flags win: `--secret NAME=VALUE` skips the persona's
  retrieval for that NAME, `--workdir` overrides the configured default (and is
  never created; it must exist), `--name` overrides a config default.

See the wrapper's own `--help`, the stack launcher's `--help` for the full flag
reference, and
[`nix/agentic-ai-stack/personas/README.md`](../agentic-ai-stack/personas/README.md)
for the launch-settings schema. The same prerequisites as
[keepass-retrieve-secret](scripts/keepass-retrieve-secret/README.md) apply for
KeePass-source secrets, plus the `llama-server-key` agenix secret for the
LLAMA key.

## One-time: legacy work persona state

The Pi agent hierarchy names a persona's agent config tree
`/var/lib/pi/.pi/agent-<persona>`, but the work persona predates it and lives in
`/var/lib/pi/.pi/agent`. `agent-migrate-persona-state` performs the one-time
host-side step that makes both names refer to the same data. Nothing in
`nix/agentic-ai-stack` does it for you: the stack carries no migration logic, so
this is an explicit pre-launch step on a host configured before the rename.

Run it once, by hand, with every session of the stack stopped:

```sh
NONO_PI='sudo -u pi env XDG_STATE_HOME=/var/lib/pi/nono-xdg-state nono'
$NONO_PI ps --json                      # [] means nothing is running
$NONO_PI stop <name>                    # each name it lists, until it prints []
agent-migrate-persona-state --dry-run   # report the decision, change nothing
agent-migrate-persona-state             # create the link
```

Reading the session list as `pi` is not optional: `nono` validates who owns its
state, so asked as anyone else — root included — it reports the shared state as
owned by a foreign uid instead of listing sessions. The script asks for it that
way itself (`sudo -u pi`), so the check it runs is authoritative whatever account
you invoke it from, and it does not depend on whether you can see the state dir
at all.

It creates exactly one symlink, `/var/lib/pi/.pi/agent-work -> agent`, and only
when `/var/lib/pi/.pi/agent` is a real directory owned by the `pi` user and
`agent-work` holds nothing at all. Nothing is copied, moved, merged,
overwritten or deleted, and pi's own files (`auth.json` included) are never read
or modified. Running it again is safe: it reports `already migrated` and leaves
the link as it is. A fresh installation (no `agent/` directory) is a successful
no-op that creates no link, so no link ever points at nothing.

It refuses, changing neither location, whenever it cannot establish that the
migration is safe: a session may still be live (the script asks `nono ps
--json` as `pi`, and only an empty JSON array means "no session": a populated
array is reported, and so are malformed or non-array output, a `nono` that cannot
be run, a probe that cannot be run as `pi`, and an answer that cannot be read
back); `agent-work` already exists as a real directory or file, which would mean
both locations hold state of their own; `agent-work` is a symlink pointing
somewhere else or dangling; `agent` or `/var/lib/pi/.pi` is a symlink, not a
directory, or owned by someone other than `pi`. Two trees that both hold state are
a human decision — the script never guesses which one is authoritative and never
merges them.

The session probe is a snapshot taken just before the link is created, not a
lock, so do not start a session of the stack between the two commands above.
The `--json` answer is parsed with `jq`, which the installed script carries
itself; nothing extra has to be on your `PATH`.

Limitations: this is host tooling for this deployment's fixed state tree, not a
general-purpose mover. It migrates no other persona, touches no session history
and no nono state, and its live-session check covers every persona rather than
just work, because `nono ps` does not report a persona. `--dry-run` never
escalates, so it reports the file-level decision without evaluating the
live-session check.

## Validating a mono flake

`mono-flake-validate` (group `mono-flake`) builds every host toplevel and
every check derivation a mono flake exports, so a flake-wide refactor can be
verified on a machine that is not the one it targets:

```sh
mono-flake-validate                                    # $PERSONAL_MONOREPO_LOCATION/nix/mono-flake-refactor
mono-flake-validate ~/src/PersonalMonorepo/nix/mono-flake
mono-flake-validate -n 2 --log-dir ./validate-logs
```

The flake path is the one argument; without it the tool requires
`PERSONAL_MONOREPO_LOCATION` and validates `nix/mono-flake-refactor` in that
checkout, and it refuses to run when it has neither. Targets are
`nixosConfigurations.<host>.config.system.build.toplevel`,
`darwinConfigurations.<host>.config.system.build.toplevel` and every
`checks.<system>.<name>`. Each is discovered with `nix eval` and built with
its own `nix build --no-link` (no `result` symlink is ever created), in
separate concurrent jobs: the CPU count by default, `-n`/`--max-parallel`
to change it. One target failing does not stop the rest; the run ends with a
per-target summary and per-category counts.

A target is skipped only when no local or configured remote builder can
provide the system and required features it asks for. The local side comes
from `system`, `extra-platforms` and `system-features` in the caller's Nix
configuration, the remote side from `builders` (including an `@file`
reference, and each builder's system list, supported features and mandatory
features). Skips alone are a successful run: `built: 0, skipped: 3` exits 0.
The exit status is non-zero for a failed build, a discovery error, or a
failed flake-level evaluation — never for a skip.

Before any target is built the tool runs `nix flake check --no-build
--all-systems`, which is its flake-level validation: the whole flake is
evaluated for every system it declares, and nothing is built there. That is
the deliberate difference from plain `nix flake check --all-systems`, which
would also try to build the checks of systems this host cannot build and
report them as failures; the per-target builds below replace it.

Limits worth knowing before trusting a green run:

- Capability detection reads only the target derivation's own `system` and
  `requiredSystemFeatures`. A dependency that needs a different system, or
  extra features, is not analysed: the run says such a target is buildable
  and the build then fails.
- It reads the Nix configuration of whoever runs it (`nix config show`), so
  a trusted-user setting, an `--option` on another command, or a system-wide
  `nix.conf` the caller cannot see is invisible here.
- Configured builders are assumed reachable. A builder that is down, out of
  space or misconfigured turns into a build failure — which is a failure,
  never a silent skip.
- Nothing is overridden: no `--builders`, no `--option`, no `--max-jobs`, so
  substitutes, caches and builder settings stay exactly as configured.

Per-target logs go to a temporary directory that is removed when the run
ends, and the tail of every failed build's log is printed with the summary;
`--log-dir DIR` keeps them instead.

## Runtime dependencies

A `run.sh`/`lib.sh` can declare a package it needs inline, right where
it's used, instead of relying on whatever happens to be on `PATH`:

```sh
: "${EXE_jq:=}" # runtime-dependency placeholder, substituted at build time
"${EXE_jq}" -r '.foo' <<<"$input"
some-tool --data-dir "${PKG_jq}/share/doc"
```

`${PKG_<name>}` expands to the package's store path, `${EXE_<name>}` to
its main executable; Nix resolves and substitutes these at flake-eval
time (so a missing package fails evaluation, not just at runtime) and
adds the referenced packages to the script's `runtimeInputs`. Every file
that uses a placeholder must declare it once, before first use, e.g.
`: "${EXE_jq:=}"` -- see [IMPLEMENTERS.md](IMPLEMENTERS.md)'s "Runtime
dependencies" section for why (shellcheck does not exempt `PKG_`/`EXE_`
from `SC2154` just for being uppercase) and for the full name-mapping
rules, the reserved `PKG_`/`EXE_` prefixes, and which script kinds
support it.

## Assembling script text from another flake

The flake exports its `#include` assembler as `lib.assembleScript`, so a
consuming flake can inline this flake's libs into its own script text without
building a package here:

```nix
{ inputs, ... }:
let
  assembled = inputs.scripts.lib.assembleScript {
    name = "my-script"; # labels error messages
    text = builtins.readFile ./my-script.sh;
    customLibraryDir = ./libs; # optional
  };
in
...
```

- `name` — the owning script's name, used only in error messages.
- `text` — the script text, already read. Every `#include <lib-name>` line
  starting at column 0 is resolved.
- `customLibraryDir` — optional. A directory of extra libs, laid out exactly
  like this flake's `scripts/libs/`: one subdirectory per lib, each holding a
  `lib.sh`, i.e. `<customLibraryDir>/<library-name>/lib.sh`. Those libs are
  added to the built-in set for that call and may `#include` built-in libs as
  well as each other. Plain files next to the lib directories are ignored; a
  subdirectory with no `lib.sh` is an error. Omit it (or pass `null`) to
  resolve against this flake's libs only, which is exactly what this flake's
  own builds do. Every call rediscovers the directory, so nothing is cached
  between calls.

The result is the assembled text: every directly or transitively included
lib in dependency-first order, each emitted once, followed by `text`
unchanged. Runtime-dependency substitution is deliberately *not* part of this
interface (it needs a `pkgs` set), so a consumer that wants `${PKG_...}` /
`${EXE_...}` handling runs the returned text through its own package build.

The assembler refuses to guess:

- a lib in `customLibraryDir` whose name is already a built-in lib throws,
  naming both directories, instead of overriding the built-in lib — the
  collision is rejected even when the text includes nothing;
- a missing lib names the including file and the missing name (and, with a
  custom directory, both places searched);
- an include cycle names the whole cycle path;
- a function defined twice names the function and both sources.

The interface is covered by the flake's own checks
(`checks.<system>.assemble-script-*`, see [IMPLEMENTERS.md](IMPLEMENTERS.md)),
so `nix build .#checks.<system>.agent-validate` exercises it.

## Modifying scripts

See [IMPLEMENTERS.md](IMPLEMENTERS.md).
