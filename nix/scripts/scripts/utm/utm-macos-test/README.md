# utm-macos-test

Manages the throwaway macOS VM that this repository's Darwin bootstrap test
runs in: one reusable, never-booted template plus one disposable clone of it,
both created through UTM's Apple virtualization backend on an Apple Silicon
host. `utm-macos-e2e` (beside this leaf) drives one whole run against that
clone; this leaf manages the VMs only.

```sh
utm-macos-test create-template   # UTM installs macOS; no IPSW to supply
utm-macos-test create-vm         # the disposable test VM
utm-macos-test provision-vm      # its single first boot (utmctl)
utm-macos-test start-vm          # boot an already provisioned VM
utm-macos-test vm-ip             # print the address UTM reports for it
utm-macos-test recreate          # destroy + recreate it, one confirmation
utm-macos-test destroy
```

## Prerequisites

- macOS **27 or newer** on Apple Silicon. UTM's image-less install, first-boot
  provisioning and guest input are all gated on that host version.
- **UTM 5.0.9 or newer** installed and scriptable. `create-template`,
  `create-vm`, `provision-vm` and `recreate` need the scripting commands for
  installing macOS without an IPSW, for registry-backed directory sharing and
  for typing into the guest, and refuse to run on an older UTM with that
  message instead of attempting a partial run. Managing VMs this script already
  recorded (`start-vm`, `vm-ip`, `destroy`) still works on an older UTM.
- **No IPSW.** `create-template` has UTM select and cache the latest
  compatible Apple restore image itself, so there is no path to pass one and
  `--ipsw-path` is refused as an unknown option.
- Permission for the terminal you run it from to control UTM when macOS asks
  ("System Settings → Privacy & Security → Automation"). A refused or blocked
  automation permission surfaces as a failed automation call, not as a hang.

## Commands

Defaults: template name `utm-macos-template`, test VM name `utm-macos-test`,
8192 MiB RAM, 65536 MiB disk, and half the host's physical CPU cores (minimum
1). `--template-name`, `--vm-name`, `--memory-mib`, `--disk-mib` and
`--cpu-cores` override them; the resource overrides apply to
`create-template`, because a clone inherits its template's configuration.

- **`create-template`** has UTM create the Apple-backend VM with no restore
  image argument, records its UTM id, starts the install, and waits for UTM to
  report it finished. Progress comes from UTM's `query install` record: while
  it says the install is running the wait continues even at 100%, and an
  install that stops before completing is reported rather than accepted.
  Progress may sit at `0` for a long time while UTM downloads the image, which
  the wait says plainly once it has repeated. The template is recorded as the
  baseline **only** if the install finished and UTM reports the VM `stopped`,
  so the recorded baseline is a stopped VM that macOS has never booted. An
  install state that cannot be read leaves the installation status **unknown**,
  and UTM's install task may still be running; that is reported as unknown
  rather than as a failed install, and the template stays recorded so it can be
  inspected. An install observed to stop before completing is reported
  separately, as is one still running at the poll limit. In every one of those
  cases no baseline is recorded, the template is never deleted or started, and
  an existing template is never overwritten.
- **`create-vm`** clones the recorded baseline into the test VM and records the
  clone's id as `pending`. It refuses a template without a recorded baseline, a
  running template, and a test VM that is already recorded. `recreate` is the
  way to start over.
- **`provision-vm`** performs the clone's single first boot through `utmctl
  start --provision-username test --provision-password-stdin
  --provision-auto-login --provision-ssh`. The password is read once from the
  terminal with no echo, handed to `utmctl` on stdin only, cleared immediately
  afterwards, and never written, logged or passed in argv; xtrace is off around
  the call even when the script itself is traced. Auto-login and Remote Login
  are what let the run reach the guest's GUI session and SSH without a hand at
  the machine. The state records `running` before the call and `done` after it,
  and a failure is recorded so the clone is never provisioned twice: a
  partially provisioned clone is deleted (`destroy`/`recreate`) instead.
- **`start-vm`** boots an already provisioned test VM and waits for UTM to
  report it `started`. It refuses a `pending` clone, an id/name mismatch, a
  missing test VM, or a test VM id equal to the template id.
- **`vm-ip`** prints the IPv4 address UTM reports for the recorded test VM **and
  nothing else**, so a caller can capture it directly. IPv6 addresses are
  ignored. It refuses to query a VM UTM does not report as `started`, and
  reports either "no address yet" or "this UTM cannot be queried" — never a
  guessed address, and never by weakening SSH host verification. This is the
  interface the orchestration in `utm-macos-e2e` uses.
- **`destroy`** deletes the disposable test VM only.
- **`recreate`** validates the template, then deletes the test VM (stopping it
  first if needed) and clones a fresh one, under a single confirmation. The
  replacement arrives `pending`, i.e. needing its own `provision-vm`.

## State and ownership

Every script-created VM is recorded in
`${XDG_STATE_HOME:-$HOME/.local/state}/utm-macos-test/state`, mode `0600`, as
`key=value` lines holding `state_version=2`, both the UTM id and the name of
the template and of the test VM, the template's baseline flag and the clone's
provisioning state. Destructive and lifecycle commands resolve their target
from that file only, then require the id to still exist in UTM **and** to still
carry the recorded name. A missing id, a renamed VM, two VMs sharing a name, or
a name that this state does not own is refused with an actionable message;
nothing is deleted, cloned over, started, or guessed at. The template is never
a target: the recorded template id is checked against the test VM id before
anything is removed, started, or queried.

The file is read strictly. An unrecognised key, a missing `state_version`, a
version this script does not know, or the old workflow's `template_prepared`
line all make every command fail closed with an explanation: the old workflow
installed macOS from a hand-picked IPSW, booted the template by hand and then
asserted it was clean, so that template is not a pristine baseline and is never
reused. Delete the state file (and the VMs it names in UTM) and start again.

If you delete a VM in UTM yourself, remove that entry (or the whole state file)
by hand; the utility deliberately has no "forget" mode, because the alternative
is guessing which UTM object a stale record meant.

## Destructive behavior

`destroy` and `recreate` print the target's name and id and require an
interactive `y`/`yes`. End of input, a refusal, an unreadable confirmation, a
target that no longer matches its recorded identity, or a VM that will not
reach `stopped` all abort with nothing deleted, and a delete that UTM accepts
but the follow-up listing still shows is reported as a failure with the state
left intact. `recreate` checks that the installed UTM can create a VM before it
deletes anything.

## What the guest does after the first boot

`provision-vm` only boots the clone. Everything after that is `utm-macos-e2e`:
it registers a private per-run shared directory with the clone, types a fixed
bootstrap into the guest's GUI Terminal through UTM's input commands, and
monitors the run over SSH that trusts only the guest's own host public key read
back through that share. The guest side of the install is
`nix/mono-flake-refactor/darwin-install.sh` plus the `utm-test-finish` wrapper,
whose `finish-setup.ok` marker is the run's only success evidence; see
[`docs/UTM-TESTING.md`](../../../mono-flake-refactor/docs/UTM-TESTING.md).

## UTM capability caveats

The AppleScript snippets live in six libs under `scripts/utm/`:
`utm-macos-automation` holds one snippet per automation action,
`utm-macos-test-support` the state, platform and ownership helpers,
`utm-macos-lifecycle` starting a guest and reading back its IP address,
`utm-macos-guest` the first-boot provisioning and the keystrokes that run the
bootstrap in the guest's GUI, `utm-macos-share` the per-run shared directory,
and `utm-macos-monitor` the strictly verified SSH monitor. They follow UTM
5.0.9's scripting dictionary:

- `make new virtual machine with properties {backend:apple, configuration:...}`
  where the configuration record is built **inside** the `tell application
  "UTM"` block and carries `name`, `os:macOS`, `memory`, `cpu cores` and
  `drives:{{guest size:...}}` — and no restore-image property at all. The
  record is built in that block because `os:macOS` and `guest size` are UTM's
  own terms: built outside it, the snippet does not compile;
- `install` and `query install`, the latter returning an `installing` /
  `progress` record whose properties are only readable **inside** the `tell
  application "UTM"` block: read outside it, UTM's record terms do not resolve
  and the query fails with `-1700` even though the query itself succeeded;
- `duplicate ... with properties {configuration:{name:...}}`;
- `update registry <vm> with {(POSIX file <path>)}`, where the direct object is
  the virtual machine itself — the dictionary has no registry-entry object —
  and `registry of <vm>` to read the shares back as a list of file objects,
  which `query-share` converts to POSIX paths and returns one per line;
- `input keystroke of <vm> text <text>` and `input scan code of <vm> codes
  <codes>` for the guest's GUI, reached after `activate`;
- `start`, `query ip`, `stop`, `delete` and `status`.

There is no `show window` command in that dictionary, so `show-window` verifies
by id that the requested VM is `started` and then activates UTM, relying on the
first boot's `start` to have opened its window. It never targets a window by
name, never starts a VM on its own behalf, and cannot prove that a window is
after all on screen. UTM reports input as unavailable when the guest has no
Apple display, which surfaces as a failed automation call and stops the run
instead of typing into nothing.

**None of this has been acceptance-tested against a real UTM 5.0.9 host and a
macOS 27 guest.** The host this was written for runs macOS 26.6.2, which the
workflow refuses, and the fixture harness proves the payloads and the state
machine rather than that UTM accepts them. Treat every host-side claim here as
unverified on real hardware. Before trusting a run, compile every snippet
`utm_automation_script` emits on that host, then run the workflow for real:
only fragmentary candidate syntax had been compiled when these snippets were
corrected, so neither the assembled snippets nor the live display behaviour
have been proven. To inspect what an installed UTM actually accepts, read its
bundled dictionary:

```sh
grep -e 'query install' -e 'guest size' -e 'shared directories' \
  /Applications/UTM.app/Contents/Resources/UTM.sdef
```

`utmctl` first-boot provisioning needs a macOS 27 or newer **guest** image as
well as a macOS 27 host: UTM's own provisioning support is what creates the
`test` user with auto-login and turns Remote Login on. A clone of a template
installed by an older UTM has no such support, and `provision-vm` reports the
failure rather than retrying.

Two further notes for real hosts: cloning goes through `duplicate`, so the
clone is byte-identical to the never-booted template and its first boot is
macOS's own first boot; and `stop` is UTM's own stop, which for a booted macOS
guest can take a while, which is why a stop is polled to `stopped` before the
delete is attempted.

`query ip` is UTM's own guest query: it returns whatever addresses the guest
reports, and on the Apple backend a guest can answer with nothing at all (still
booting, or no address on the shared network). `vm-ip` polls and then reports
that plainly. It never falls back to an address parsed out of DHCP leases or ARP
tables, and nothing here weakens SSH host-key verification.

`do shell script` joins the output of the commands it runs with carriage
returns, so the four host facts come back as one CR-separated string rather
than four lines; the fixture `osascript` writes LF, and `FAKE_UTM_HOST_REPLY`
replays any other raw reply. `utm_host_facts` normalizes CR, CRLF and LF, and
refuses a reply that is not exactly four facts rather than guessing where one
ends.

`UTM_MACOS_TEST_OSASCRIPT`, `UTM_MACOS_UTMCTL`, `UTM_MACOS_GUEST_USER` and
`UTM_MACOS_TEST_STATE_DIR` exist so this script's harness can run without UTM
and without touching live state; the `UTM_MACOS_TEST_*_POLL_SECONDS`,
`_POLL_ATTEMPTS` and `_INSTALL_QUIET_CHECKS` overrides exist for the same
reason. None of them are supported runtime knobs, and every one of them is
validated as a whole number of seconds (or a positive count) rather than
trusted.

## Tests

`test.sh` runs the built script against `osascript-mock`, a fixture stand-in for
`osascript` that keeps fake VMs in a file, answers every host fact from the
environment, replays the install state and the guest IP addresses from scripted
sequences, records the AppleScript text it is handed, and records every call so
the harness can assert both the arguments and the order of the automation
steps. `utmctl-mock` stands in for the first boot, recording argv and draining
the password from stdin. Neither ever contacts UTM. The scaffolding it shares
lives in the `utm-macos-test-harness` lib, which `test.sh` includes.

```sh
nix build .#checks.aarch64-darwin.utm-macos-test-test
```

The harness covers usage and argument validation, defaults and overrides,
platform and UTM-version guards, the UTM 5.0.9 refusal, the removal of every
IPSW option, the full create/install flow including the AppleScript selectors
UTM is sent and the configuration record being built inside the `tell
application "UTM"` block, an install that is still running at full progress,
an install that
stops before completing, an install whose state cannot be read (reported as an
unknown status rather than a failed install, with the record dereferenced
inside the `tell application "UTM"` block), the
never-booted-baseline gate, cloning, first-boot provisioning (including that
the password reaches `utmctl` on stdin only and is absent from stdout, argv and
an xtrace), a provisioning that must never be retried, `start-vm` and `vm-ip`
(including an address that only appears on a later poll, an IPv6-only answer,
and a UTM that cannot be queried), legacy and unknown state failing closed,
name collision and stale/renamed state protection, template safety,
confirmation refusal and end of input, stop-then-delete ordering, a stop that
never completes, a delete UTM claims but does not perform, `recreate` ordering,
shell argument quoting, and persisted state. It is part of the scripts flake's
`agent-validate` aggregate.
