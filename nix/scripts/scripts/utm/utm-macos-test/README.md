# utm-macos-test

Manages the throwaway macOS VM that this repository's Darwin bootstrap test
runs in: one reusable, manually prepared template plus one disposable clone of
it, both created through UTM's Apple virtualization backend on an Apple Silicon
host.

```sh
utm-macos-test create-template --ipsw-path ~/Downloads/UniversalMac.ipsw
utm-macos-test mark-prepared
utm-macos-test create-vm          # the disposable test VM
utm-macos-test recreate           # destroy + recreate it, one confirmation
utm-macos-test destroy
```

## Prerequisites

- macOS 12 or newer on Apple Silicon (UTM's Apple backend cannot run a macOS
  guest anywhere else), with UTM 4 or newer installed and scriptable.
- A macOS IPSW **already on disk**. This utility never downloads one, and only
  accepts a local, readable regular file.
- Permission for the terminal you run it from to control UTM when macOS asks
  ("System Settings → Privacy & Security → Automation"). A refused or blocked
  automation permission surfaces as a failed automation call, not as a hang.
- The template's own baseline is created by hand (see below). Nothing here
  installs Nix or Homebrew, checks out this repository, or provisions a
  credential, and no password is ever stored.

## Commands

Defaults: template name `utm-macos-template`, test VM name `utm-macos-test`,
8192 MiB RAM, 65536 MiB disk, and half the host's physical CPU cores (minimum
1). `--template-name`, `--vm-name`, `--memory-mib`, `--disk-mib` and
`--cpu-cores` override them; the resource overrides apply to
`create-template`, because a clone inherits its template's configuration.

- **`create-template`** creates the template VM from `--ipsw-path`, records its
  UTM id, starts the macOS install, and waits for the install to report
  completion. Install progress is polled; an install that fails or raises is
  reported and the template stays recorded so you can inspect it in UTM. An
  existing template is never overwritten.
- **`mark-prepared`** is the explicit gate between "macOS installed" and "this
  template is a clean baseline". It requires the recorded template to still
  exist under its recorded name and to be shut down.
- **`create-vm`** clones the prepared template into the test VM and records the
  clone's id. It refuses an unprepared template, a running template, and a test
  VM that is already recorded. `recreate` is the way to start over.
- **`destroy`** deletes the disposable test VM only.
- **`recreate`** validates the template, then deletes the test VM (stopping it
  first if needed) and clones a fresh one, under a single confirmation.

## Preparing the clean baseline

After `create-template` finishes:

1. Start the template in UTM and complete Setup Assistant by hand.
2. Create a clean local user named `test`.
3. Install nothing in the guest: no Nix, no Homebrew, no repository checkout,
   no secrets. The bootstrap test is supposed to fetch the configuration and
   install Nix itself.
4. Shut the VM down (`stopped`, not `paused`).
5. `utm-macos-test mark-prepared`.

## State and ownership

Every script-created VM is recorded in
`${XDG_STATE_HOME:-$HOME/.local/state}/utm-macos-test/state`, mode `0600`, as
`key=value` lines holding both the UTM id and the name of the template and of
the test VM. Destructive commands resolve their target from that file only,
then require the id to still exist in UTM **and** to still carry the recorded
name. A missing id, a renamed VM, two VMs sharing a name, or a name that this
state does not own is refused with an actionable message; nothing is deleted,
cloned over, or guessed at. The template is never a delete target: the recorded
template id is checked against the test VM id before anything is removed.

If you delete a VM in UTM yourself, remove that entry (or the whole state file)
by hand; the utility deliberately has no "forget" mode, because the alternative
is guessing which UTM object a stale record meant.

## Destructive behavior

`destroy` and `recreate` print the target's name and id and require an
interactive `y`/`yes`. End of input, a refusal, an unreadable confirmation, a
target that no longer matches its recorded identity, or a VM that will not
reach `stopped` all abort with nothing deleted, and a delete that UTM accepts
but the follow-up listing still shows is reported as a failure with the state
left intact. `recreate` validates the template before it deletes anything.

## UTM capability caveats

The AppleScript snippets live in the `utm-macos-automation` lib (group `utm`)
and follow UTM's scripting dictionary: `make new virtual machine` with
`backend:apple`, `mac recovery ipsw file`, `memory`, `cpu cores` and
`drives:{{name, guest size}}`, plus `install`, `install progress`, `duplicate`,
`stop`, `delete`, `status`. UTM's dictionary has changed across releases, so on
an older (or newer) build one of those selectors can be missing or renamed: the
script then fails that automation call loudly, with the automation error text,
instead of pretending the step worked. To inspect what the installed UTM
accepts:

```sh
sdef /Applications/UTM.app/Contents/Resources/UTM.sdef | grep -i -e ipsw -e 'install progress'
```

Two further notes for real hosts: cloning goes through `duplicate`, so the
clone is byte-identical to the prepared template and a fresh boot runs first-boot
setup for the VM rather than for macOS; and `stop` is UTM's own stop, which for
a booted macOS guest can take a while, which is why a stop is polled to
`stopped` before the delete is attempted.

`UTM_MACOS_TEST_OSASCRIPT` and `UTM_MACOS_TEST_STATE_DIR` exist so this
script's harness can run without UTM and without touching live state. They are
not supported runtime knobs.

## Tests

`test.sh` runs the built script against `osascript-mock`, a fixture stand-in for
`osascript` that keeps fake VMs in a file, answers every host fact from the
environment, and records every call so the harness can assert both the
arguments and the order of the automation steps. It never contacts UTM.

```sh
nix build .#checks.aarch64-darwin.utm-macos-test-test
```

The harness covers usage and argument validation, defaults and overrides,
platform and UTM-version guards, IPSW validation, the full create/install flow,
install failure and install timeout, the `mark-prepared` gate, cloning, name
collision and stale/renamed state protection, template safety, confirmation
refusal and end of input, stop-then-delete ordering, a stop that never
completes, a delete UTM claims but does not perform, `recreate` ordering, shell
argument quoting, and persisted state. It is part of the scripts flake's
`agent-validate` aggregate, so it also runs on Linux hosts, where nothing
macOS-specific is reachable because every host fact comes from the mock.
