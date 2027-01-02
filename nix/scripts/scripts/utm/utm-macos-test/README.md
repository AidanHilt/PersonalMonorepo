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
- **`create-vm`** clones the recorded baseline into the test VM, identifies the
  clone from UTM's inventory (see [Clone
  identification](#clone-identification)) and records its id as `pending`. It
  refuses a template without a recorded baseline, a running template, and a test
  VM that is already recorded. `recreate` is the way to start over.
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
  guessed address, and never by weakening SSH host verification. `utm-macos-e2e`
  deliberately does **not** use it: a bridged clone is known to have reported a
  stale shared-network address here, so that run waits for the address the
  guest publishes itself.
- **`destroy`** deletes the disposable test VM only.
- **`recreate`** validates the template, then deletes the test VM (stopping it
  first if needed) and clones a fresh one, under a single confirmation. The
  replacement arrives `pending`, i.e. needing its own `provision-vm`.

## Clone identification

UTM 5.0.9's `duplicate` returns no clone reference
(`UTMScriptingVirtualMachineImpl.clone` is an `@objc func` with no return value),
so there is nothing to capture from the call; the clone is identified from UTM's
inventory instead. Around the `duplicate`:

1. before anything is duplicated, the recorded template is looked up by id and
   name and required to be `stopped`, and the name the clone will get must not
   already be in use; every pre-existing id is noted;
2. after UTM accepts the `duplicate`, the inventory is read again, and exactly
   one VM that was not there before must carry the requested name, with a
   non-empty id that is neither the template's nor any pre-existing id, UTM must
   report it `stopped`, and the template must still carry its own id and name;
3. only then are the clone's name, id and `pending` provisioning state recorded.

Anything else records nothing and touches no VM: a name collision, two
candidates, a reused id, a running clone, an unreadable inventory and a renamed
template are each refused with the reason.

A `duplicate` that errors, or an inventory that cannot be read back after UTM
accepted it, is an **unknown** outcome rather than a failed clone: UTM may well
have created the VM. Both cases say so plainly and leave everything alone — the
template, any orphan and the state file. Inspect UTM before retrying, and if a
VM named like the clone is there, remove it in UTM yourself: nothing here adopts
an unmanaged VM or deletes one on its own, and the installed template is never a
target.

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
it bridges the clone's one network interface to a host interface before that
first boot, registers a private per-run shared directory with the clone, waits
60 seconds once, opens the guest's Terminal and has it open System Settings at
Full Disk Access, waits for you to grant Terminal access there and reopen it,
types a fixed bootstrap into the guest's GUI Terminal through UTM's input
commands, and monitors the run over SSH that trusts only the guest's own host
public key and the address the guest published through that share.

The bootstrap is what asks the guest's own `sshd` for its host key: it opens one
bare TCP connection to `127.0.0.1:22` — no data sent, nothing authenticated, no
banner read — because a socket-activated `sshd` only creates its host key when
something connects. Doing it from inside the guest is deliberate: this host
never needs the guest's address in advance, and UTM's own address view for a
bridged clone has been observed to stay on a stale shared-network address. The
60-second wait that follows is a fixed delay, logged as one: the guest's desktop
cannot be detected from the host, so it is not evidence that the desktop, or
anything else in the guest, is ready. The shorter settle between the individual
GUI actions (3 seconds) is a separate setting and is unchanged.

The guest's own side of that handshake is bounded too: the localhost connection
is attempted for a bounded minute before it writes `failed-sshd-trigger`, and
the bootstrap then polls `/etc/ssh/ssh_host_ed25519_key.pub` and its own default
route's address for a bounded minute before it writes `failed-no-host-key` or
`failed-no-guest-address`. It publishes the two together, atomically, so a key
that appears a moment after the keystrokes is still published through the
share, while a missing key or an address that is loopback, link-local or
malformed still fails the run explicitly.

The share is created and registered by its **physical** path: repeated and
trailing separators and `.` and `..` components are collapsed and symlinked
ancestors resolved before anything is created, and the directory UTM reads back
is compared to the one this run created as a filesystem identity rather than as
a string. macOS reports POSIX paths through `/private` and adds a trailing
separator — `/var/folders/...` reads back as `/private/var/folders/.../` — which
is an alias of the same directory, not a mismatch. Before the guest is booted
the readback must name exactly one directory, that entry must exist, it must not
be a symlink at the share's own leaf, it must resolve to the per-run directory,
and that directory must still be the private one the invoking user owns. A
share root is refused when it physically resolves inside your home directory or
inside the checkout the run was started from, aliases and `..` included, and
nothing is created there.

The guest side of the install is
`nix/mono-flake-refactor/darwin-install.sh` plus the `utm-test-finish` wrapper,
whose `finish-setup.ok` marker is the run's only success evidence; see
[`docs/UTM-TESTING.md`](../../../mono-flake-refactor/docs/UTM-TESTING.md).

## The manual Full Disk Access step

A fresh clone's Terminal is denied the paths the installer and Home Manager
activation write to: a real run reached the installer and failed creating
`~/Library/Application Support/Firefox` with `Operation not permitted`, and
granting Terminal Full Disk Access in the guest by hand (then quitting and
reopening Terminal) made the same test succeed. Only a human at the VM window
can make that grant, so `utm-macos-e2e run` asks for it rather than working
around it. It types
`open 'x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles'`
into the guest's Terminal, speaks and prints exactly `Enable Terminal Full Disk
Access`, and waits on the host terminal for the prompt `Enabled and reopened?`,
whose default is no. Turn Terminal on in that list, quit Terminal, reopen it,
then answer `y`. A refusal, an empty answer or an end of input stops the run
before the bootstrap is typed and before anything connects over SSH. The grant
is per clone, so expect the prompt on every fresh clone; nothing here
pre-authorizes, bypasses or scripts the privacy setting, and UTM accepting the
keystrokes is not evidence that the pane opened or that access was granted.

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
- `duplicate ... with properties {configuration:{name:...}}`, which returns no
  reference to the new VM: the clone is found in a fresh inventory read, as
  described under [Clone identification](#clone-identification);
- `update registry <vm> with {(POSIX file <path>)}`, where the direct object is
  the virtual machine itself — the dictionary has no registry-entry object —
  and `registry of <vm>` to read the shares back as a list of file objects,
  which `query-share` converts to POSIX paths and returns one per line. That
  coercion yields the resolved physical path with a trailing separator, so the
  share's registration is verified by filesystem identity rather than by string;
- `input keystroke of <vm> text <text> [with modifiers <list>]` and `input
  scan code of <vm> codes <codes>` for the guest's GUI, reached after
  `activate`;
- `start`, `query ip`, `stop`, `delete` and `status`.

Guest keys have to match what UTM's input implementation actually accepts. Its
scan codes are PC AT set 1 make codes, a key is held from its make code until
its break code arrives, and an extended key carries the `0xE0` prefix: Left
Command is `0xE05B`, not `0x5B`. Command-modified input is offered at a higher
level as well — `input keystroke of <vm> text " " with modifiers {command}` —
where UTM presses and releases the modifier itself. Spotlight is opened through
that form by a dedicated `input-command-space` action that takes the VM id and
nothing else, so no caller can supply its own modifier or extra input; sending
raw Command and Space scan codes instead is what the first real clone rejected
with "One or more required parameters are missing or invalid". Return is sent
as press `28` and release `156` inside a single `input scan code` call at both
places the workflow needs it, so a run that fails partway never leaves the key
held down.

There is no `show window` command in that dictionary, so `show-window` verifies
by id that the requested VM is `started` and then activates UTM, relying on the
first boot's `start` to have opened its window. It never targets a window by
name, never starts a VM on its own behalf, and cannot prove that a window is
after all on screen. UTM reports input as unavailable when the guest has no
Apple display, which surfaces as a failed automation call and stops the run
instead of typing into nothing.

**The host half has been run for real three times.** On macOS 27.3.1 with UTM
5.0.9, `create-template` created and installed the template and recorded it as
the stopped, never-booted baseline; the run that followed failed at the clone
step, which is why `duplicate` is no longer read for a return value. A later run
provisioned a fresh clone, read its address back from UTM, and then failed on
its first guest keystroke: UTM refused the raw Command/Space scan-code sequence
with "One or more required parameters are missing or invalid". The dictionary's
own modified keystroke replaced it. The third, bridged run reached the guest's
installer, which failed creating `~/Library/Application Support/Firefox` with
`Operation not permitted` until Terminal was granted Full Disk Access by hand
(see [The manual Full Disk Access
step](#the-manual-full-disk-access-step)) — so guest input, the shared
directory and the bootstrap are exercised on real hardware, while the endpoint
record and the SSH monitor still are not. The fixture harness proves the
payloads and the state machine rather than that UTM accepts them, so a sequence
UTM's dictionary takes still says nothing about what the guest receives. Before
trusting a run, compile every snippet `utm_automation_script` emits on that host,
then run the workflow for real. To inspect what an installed UTM actually
accepts, read its bundled dictionary:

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
macOS's own first boot; the clone is whatever UTM adds to its inventory under
the requested name, so a clone UTM created without the workflow recording it is
an orphan to remove in UTM by hand; and `stop` is UTM's own stop, which for a
booted macOS guest can take a while, which is why a stop is polled to `stopped`
before the delete is attempted.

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
steps. Its `duplicate` records a clone and prints nothing, the way UTM 5.0.9
behaves; `FAKE_UTM_DUPLICATE_*` and `FAKE_UTM_LIST_FAIL_IF_ID` drive the variants
of that call the clone identification has to refuse. `utmctl-mock` stands in for
the first boot, recording argv and draining the password from stdin. Neither
ever contacts UTM. The scaffolding it shares lives in the
`utm-macos-test-harness` lib, which `test.sh` includes.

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
never-booted-baseline gate, cloning and the clone identification that follows it
(a duplicate that reports nothing, an unrelated new VM, two VMs with the
clone's name, a running clone, a clone reusing a recorded id, a `duplicate` that
errors after creating the clone, an unreadable inventory after the duplicate, a
renamed template), first-boot provisioning (including that
the password reaches `utmctl` on stdin only and is absent from stdout, argv and
an xtrace), a provisioning that must never be retried, `start-vm` and `vm-ip`
(including an address that only appears on a later poll, an IPv6-only answer,
and a UTM that cannot be queried), legacy and unknown state failing closed,
name collision and stale/renamed state protection, template safety,
confirmation refusal and end of input, stop-then-delete ordering, a stop that
never completes, a delete UTM claims but does not perform, `recreate` ordering,
shell argument quoting, and persisted state. It is part of the scripts flake's
`agent-validate` aggregate.
