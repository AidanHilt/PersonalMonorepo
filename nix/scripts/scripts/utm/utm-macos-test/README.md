# utm-macos-test

Manages the throwaway macOS VM that this repository's Darwin bootstrap test
runs in: one reusable, manually prepared template plus one disposable clone of
it, both created through UTM's Apple virtualization backend on an Apple Silicon
host.

```sh
utm-macos-test create-template --ipsw-path ~/Downloads/UniversalMac.ipsw
utm-macos-test mark-prepared
utm-macos-test create-vm          # the disposable test VM
utm-macos-test start-vm           # boot it
utm-macos-test vm-ip              # print the address UTM reports for it
utm-macos-test recreate           # destroy + recreate it, one confirmation
utm-macos-test destroy
```

## Prerequisites

- macOS 12 or newer on Apple Silicon (UTM's Apple backend cannot run a macOS
  guest anywhere else).
- **UTM 5 or newer** installed and scriptable. `create-template`, `create-vm`
  and `recreate` need the scripting commands UTM 5 adds for installing macOS
  from an IPSW, and refuse to run on an older UTM with that message instead of
  attempting a partial creation. Managing VMs this script already recorded
  (`start-vm`, `vm-ip`, `destroy`) still works on an older UTM.
- A macOS IPSW **already on disk**. This utility never downloads one, and only
  accepts a local, readable regular file.
- Permission for the terminal you run it from to control UTM when macOS asks
  ("System Settings → Privacy & Security → Automation"). A refused or blocked
  automation permission surfaces as a failed automation call, not as a hang.
- The template's own baseline is created by hand (see below). Nothing here
  installs Nix or Homebrew, checks out this repository, or provisions a
  credential, and no password or private key is ever stored.

## Commands

Defaults: template name `utm-macos-template`, test VM name `utm-macos-test`,
8192 MiB RAM, 65536 MiB disk, and half the host's physical CPU cores (minimum
1). `--template-name`, `--vm-name`, `--memory-mib`, `--disk-mib` and
`--cpu-cores` override them; the resource overrides apply to
`create-template`, because a clone inherits its template's configuration.

- **`create-template`** creates the template VM from `--ipsw-path`, records its
  UTM id, starts the macOS install, and waits for UTM to report the install
  finished. Progress comes from UTM's `query install` record: while it says the
  install is still running the wait continues even at 100%, and an install that
  stops before completing is reported rather than accepted. A failed or
  unreadable install state, or an install still running after the last check,
  leaves the template recorded so you can inspect it in UTM. An existing
  template is never overwritten.
- **`mark-prepared`** is the explicit gate between "macOS installed" and "this
  template is a clean baseline". It requires the recorded template to still
  exist under its recorded name and to be shut down. It records your assertion;
  it cannot verify what the guest contains, so do the preparation below first.
- **`create-vm`** clones the prepared template into the test VM and records the
  clone's id. It refuses an unprepared template, a running template, and a test
  VM that is already recorded. `recreate` is the way to start over.
- **`start-vm`** boots the recorded test VM (or resumes it) and waits for UTM to
  report it `started`. It touches nothing else: an id/name mismatch, a missing
  test VM, or a test VM id equal to the template id is refused.
- **`vm-ip`** prints the IPv4 address UTM reports for the recorded test VM **and
  nothing else**, so a caller can capture it directly. IPv6 addresses are
  ignored. It refuses to query a VM UTM does not report as `started`, and
  reports either "no address yet" or "this UTM cannot be queried" — never a
  guessed address, and never by weakening SSH host verification. This pair is
  the stable interface for the orchestration that boots a test clone and starts
  a GUI bootstrap test in it over SSH.
- **`destroy`** deletes the disposable test VM only.
- **`recreate`** validates the template, then deletes the test VM (stopping it
  first if needed) and clones a fresh one, under a single confirmation.

## Preparing the clean baseline

After `create-template` finishes:

1. Start the template in UTM and complete Setup Assistant by hand.
2. Create a clean local user named `test`, with automatic login enabled.
3. Enable Remote Login (System Settings → General → Sharing → Remote Login) so
   the bootstrap test can reach the guest over SSH.
4. Authorize this repository's two admin public keys for that user — the
   `aidan@hyperion` and `aidan@big-boi-desktop` entries that
   `nix/mono-flake/modules/roles/universal/universal-base.nix` already trusts —
   in the test user's `~/.ssh/authorized_keys`. Public keys only: this utility
   stores no private key, and the guest must not hold one.
5. Install nothing in the guest: no Nix, no Homebrew, no repository checkout,
   no secrets. The bootstrap test is supposed to fetch the configuration and
   install Nix itself.
6. Shut the VM down (`stopped`, not `paused`).
7. `utm-macos-test mark-prepared`.

## State and ownership

Every script-created VM is recorded in
`${XDG_STATE_HOME:-$HOME/.local/state}/utm-macos-test/state`, mode `0600`, as
`key=value` lines holding both the UTM id and the name of the template and of
the test VM. Destructive and lifecycle commands resolve their target from that
file only, then require the id to still exist in UTM **and** to still carry the
recorded name. A missing id, a renamed VM, two VMs sharing a name, or a name
that this state does not own is refused with an actionable message; nothing is
deleted, cloned over, started, or guessed at. The template is never a target:
the recorded template id is checked against the test VM id before anything is
removed, started, or queried.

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

## UTM capability caveats

The AppleScript snippets live in three libs under `scripts/utm/`:
`utm-macos-automation` holds one snippet per automation action,
`utm-macos-test-support` the state, platform and ownership helpers, and
`utm-macos-lifecycle` starting a guest and reading back its IP address. They
follow UTM 5's scripting dictionary:

- `make new virtual machine with properties {backend:apple, configuration:...}`
  where the configuration carries `name`, `os:macOS`, `memory`, `cpu cores`,
  `macRecoveryIpsw` and `drives:{{guest size:...}}`;
- `install` and `query install`, the latter returning an `installing` /
  `progress` record;
- `duplicate ... with properties {configuration:{name:...}}`;
- `start`, `query ip`, `stop`, `delete` and `status`.

The installed UTM on the machine this was written for is 4.7.5, whose bundled
dictionary has none of the install commands and no `macRecoveryIpsw` property.
That is why the create path is gated on UTM 5 and why the snippets are written
against UTM 5's documented dictionary only — **they have not been
acceptance-tested against a real UTM 5 host yet**, and the fixture harness
proves the payloads and the state machine, not that UTM accepts them. To inspect
what the installed UTM actually accepts, read its bundled dictionary directly;
no Xcode or `sdef` GUI tool is needed:

```sh
grep -e macRecoveryIpsw -e 'query install' -e 'guest size' \
  /Applications/UTM.app/Contents/Resources/UTM.sdef
```

Two further notes for real hosts: cloning goes through `duplicate`, so the
clone is byte-identical to the prepared template and a fresh boot runs first-boot
setup for the VM rather than for macOS; and `stop` is UTM's own stop, which for
a booted macOS guest can take a while, which is why a stop is polled to
`stopped` before the delete is attempted.

`query ip` is UTM's own guest query: it returns whatever addresses the guest
reports, and on the Apple backend a guest can answer with nothing at all (still
booting, or no address on the shared network). `vm-ip` polls and then reports
that plainly. It never falls back to an address parsed out of DHCP leases or ARP
tables, and nothing here weakens SSH host-key verification.

`UTM_MACOS_TEST_OSASCRIPT` and `UTM_MACOS_TEST_STATE_DIR` exist so this
script's harness can run without UTM and without touching live state; the
`UTM_MACOS_TEST_*_POLL_SECONDS`/`_POLL_ATTEMPTS` overrides exist for the same
reason. None of them are supported runtime knobs.

## Tests

`test.sh` runs the built script against `osascript-mock`, a fixture stand-in for
`osascript` that keeps fake VMs in a file, answers every host fact from the
environment, replays the install state and the guest IP addresses from scripted
sequences, records the AppleScript text it is handed, and records every call so
the harness can assert both the arguments and the order of the automation
steps. It never contacts UTM. The scaffolding it shares lives in the
`utm-macos-test-harness` lib, which `test.sh` includes.

```sh
nix build .#checks.aarch64-darwin.utm-macos-test-test
```

The harness covers usage and argument validation, defaults and overrides,
platform and UTM-version guards, the UTM 5 creation refusal, IPSW validation,
the full create/install flow including the AppleScript selectors UTM is sent,
an install that is still running at full progress, an install that stops before
completing, an install whose state cannot be read, the `mark-prepared` gate,
cloning, name collision and stale/renamed state protection, template safety,
confirmation refusal and end of input, stop-then-delete ordering, a stop that
never completes, a delete UTM claims but does not perform, `start-vm` and
`vm-ip` (including an address that only appears on a later poll, an IPv6-only
answer, and a UTM that cannot be queried), `recreate` ordering, shell argument
quoting, and persisted state. It is part of the scripts flake's
`agent-validate` aggregate, so it also runs on Linux hosts, where nothing
macOS-specific is reachable because every host fact comes from the mock.
