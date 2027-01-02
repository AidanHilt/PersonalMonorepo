# UTM macOS test VM

`machines/aarch64-darwin/utm-macos-test` exists so the personal-Mac
configuration can be exercised on a disposable guest instead of a second
physical machine. This document covers what has to be true in the guest, what
a run does in order, what the interactive finish step and its completion marker
mean, and what is still unverified.

Two halves meet here. The **host** half is the `nix/scripts` flake's
`utm-macos-test` (create, clone, provision, destroy) and `utm-macos-e2e`
(register the per-run share, type the bootstrap, monitor over SSH); it needs
macOS 27 or newer and UTM 5.0.9 or newer. Only `create-template` has been run
against them so far.
The **guest** half is this flake: `darwin-install.sh` and the test-only
`utm-test-finish` wrapper it `exec`s. The installer's privileged rebuild passes
`--extra-experimental-features 'nix-command flakes'` on the command line, so it
does not depend on the guest root's own Nix configuration enabling them.

From the agent sandbox, host-side commands go through the host command handoff
(`agent-command-suggest` / `agent-command-run`), never a direct SSH call.

## Unverified on real hardware

These were written on a host running macOS 26.6.2, which both host scripts
refuse, so nothing host-side could run there. One real attempt has since been
made on macOS 27.3.1 with UTM 5.0.9: `create-template` created the VM, installed
macOS from Apple's own latest compatible image, and recorded the stopped,
never-booted baseline. The end-to-end run that followed failed at the clone
step, because UTM's `duplicate` returns no reference to the new VM and the
AppleScript read one anyway. The clone step now identifies its clone from UTM's
inventory (see the second step under
[What the run does, in order](#what-the-run-does-in-order)), and that correction
has not been re-tested on real hardware. The per-run share's registration is
read back and compared by physical path, which the mock proves for aliased,
doubled-separator and trailing-separator replies; the `/var` → `/private/var`
alias a real host returns is reproduced with a symlinked ancestor. Still
unverified:

- the clone step, registry-backed directory sharing, `input … keystroke` and
  `input … scan code` are written against UTM 5.0.9's documented dictionary and
  proven only against a mock. The dictionary has no `show window` command, so
  the display is whatever UTM's own first-boot `start` opened and the workflow
  only activates UTM before typing;
- `utmctl start --provision-password-stdin --provision-auto-login
  --provision-ssh` is likewise unproven, and needs a macOS 27 **guest** image
  as well as a macOS 27 host;
- bridged networking is configured the same way: the run reads the clone's
  `configuration`, requires exactly one `network interfaces` entry, sets its
  `mode` to `bridged` and its `host interface` to the chosen host interface,
  writes it back with `update configuration`, and verifies both by reading the
  configuration again. Whether a real UTM accepts that write on a stopped
  clone, and whether it reports `host interface` for a `shared` interface at
  all (the readback tolerates a missing value), are mock-only claims. What the
  mock does prove is the surrounding discipline: the interface comes from the
  host's default route or an explicit override, a loopback or unreadable route
  is refused before anything is cloned, exactly one network interface is
  required, and a readback that disagrees stops the run before the guest boots;
- the address the guest publishes is the one its own default route gives it,
  read with `route -n get default` and `ifconfig` inside the guest. That is
  ordinary macOS tooling, but no real guest has been asked for it. UTM's own
  `query ip` is deliberately not part of the path: on this host it kept
  reporting a stale shared-network address (`192.168.64.34`) for clones that
  had in fact taken a bridged address from the Wi-Fi network;
- whether the guest's GUI Terminal is reachable at all after provisioning (the
  display window has to be open for input to be delivered) is a real-hardware
  question.

Nothing in this workflow claims real GUI reliability. Real host and guest
acceptance is a human task; a passing mocked suite means the payloads and the
state machine are consistent, not that UTM accepts them.

## What the run does, in order

1. `utm-macos-test create-template` has UTM create the Apple-backend VM with no
   restore image argument — UTM selects and caches the latest compatible Apple
   image itself — install macOS into it, and waits for `query install` to
   report completion. The template is recorded as the baseline only when the
   install finished and UTM reports it `stopped`: a macOS install that has
   never booted.
2. `utm-macos-test create-vm` clones that baseline into `utm-macos-test`, and
   the state records the clone as `pending`. `utm-macos-e2e run` recreates its
   own clone the same way. UTM's `duplicate` returns no reference to the new VM,
   so the clone is identified from UTM's inventory: exactly one VM that was not
   listed before must appear under the requested name, stopped, with an id of
   its own that is not the template's. Only then is anything recorded. A
   `duplicate` that errors, or an inventory that cannot be read back afterwards,
   leaves the outcome **unknown** rather than reporting a failed clone: inspect
   UTM before retrying, and remove any VM the duplicate left behind in UTM by
   hand. Nothing here adopts an unmanaged VM or deletes one on its own, and the
   template is never a target.

   The first real run left exactly such an orphan — UTM had created a stopped
   `utm-macos-test` that the state never recorded. It stays there until someone
   removes it in UTM; the installed template is not the thing to delete.
3. `utm-macos-e2e run` chooses the host interface to bridge the clone to — the
   interface carrying the host's default route, or `--bridge-interface` — and
   refuses before anything is cloned if it cannot be read or is loopback. It
   then verifies the SSH key it may offer, and, while the fresh clone is still
   stopped, sets that clone's one network interface to bridged mode on that
   interface through UTM's AppleScript dictionary and requires UTM's own
   readback to agree; a configuration it does not understand, or a readback
   that disagrees, stops the run before the guest boots. Only the clone is
   changed: the template, this host's DNS and this host's own network
   configuration are never touched, and there is no host-side network setup.
   Then comes the clone's single first boot through `utmctl start
   --provision-username test --provision-password-stdin --provision-auto-login
   --provision-ssh`. The password is read once with no echo, passed on stdin
   only, and never stored, logged or passed in argv. Provisioning is what
   creates the `test` user (the host's `machine-config.username`), enables
   auto-login and turns Remote Login on, so no part of the guest baseline is
   prepared by hand and a failed provisioning is never retried — the clone is
   destroyed instead.
4. `run` creates a private per-run shared directory (`0700`) under a root that
   must not resolve inside `$HOME` or inside the checkout the run was started
   from, writes the fixed guest bootstrap and this repository's two admin public
   keys (`aidan@hyperion`, `aidan@big-boi-desktop`) into it, and registers it as
   the clone's **only** shared directory through the virtual machine's registry.
   Root and share are prepared by their physical paths, so repeated and trailing
   separators and `.`/`..` components are collapsed and symlinked ancestors
   resolved before anything is created. UTM reads the registry back as file
   objects whose POSIX paths come back through `/private` and with a trailing
   separator; the run canonicalizes that entry and compares it to the directory
   it created as one filesystem identity. The readback must name exactly one
   directory, it must exist, it must not be a symlink at the share's leaf, and it
   must resolve to that same private, invoking-user-owned directory, or the run
   stops before the guest boots.
5. `run` waits 60 seconds once — a fixed delay that says nothing about whether
   the guest's desktop is ready — then activates UTM for the VM's display window
   and launches Terminal in the guest. It then has the guest open System
   Settings at Full Disk Access and stops for the manual step below; only after
   you confirm that step does it type exactly `bash '<share>/bootstrap.sh'`
   into the guest's Terminal, which it brings back up first so the keystrokes
   cannot land in the settings app. The bootstrap installs the two public keys
   into the `test` user's `authorized_keys`, opens one bare TCP connection to
   its own `127.0.0.1:22` (bounded, no data) which is what asks a
   socket-activated `sshd` to create its host key, waits boundedly for that key
   and for a usable IPv4 address on the guest's own default-route interface,
   publishes both as one record back through the share (atomic `tmp` plus
   rename, carrying this run's id and clone id as a marker), fetches
   `darwin-install.sh` for the branch under test, and runs it with
   `DARWIN_INSTALL_UTM_RUN_ID` set. It never carries a private key, a password
   or a token.
6. `run` reads that record from the share, refuses anything stale, malformed,
   symlinked, not ssh-ed25519, loopback, link-local or otherwise unusable,
   writes a per-run `known_hosts` with that one key against the address the
   guest published, and monitors over SSH with `StrictHostKeyChecking=yes`,
   `GlobalKnownHostsFile=/dev/null`, `UpdateHostKeys=no`, `BatchMode=yes` and no
   password or keyboard-interactive authentication. There is no `ssh-keyscan`,
   no fingerprint prompt and no fallback to an address or a key from anywhere
   else. UTM's own `query ip` view is not consulted on this path: it has been
   observed to keep reporting a stale shared-network address for a clone that
   is really on the bridged network.
7. Every failure — a missing share, an unconfirmed Full Disk Access step, a
   share association that cannot be verified, a clone whose network cannot be
   bridged and read back, a guest that never starts the bootstrap, an
   unpublished or unusable endpoint record, a bootstrap phase that starts with
   `failed-`, a finish phase of `setup-failed`, SSH that never answers, or the
   deadline — is reported as a failure. Monitoring is bounded by a wall-clock deadline that also covers
   time spent inside `ssh`, so a run always ends. Each poll's remote command
   prints the guest's phases and then whatever logs exist, so a missing
   `finish-setup.log` never hides a phase the guest has already reported: a run
   that failed at `failed-installer-fetch` is reported at once rather than
   waited on for hours, while a connection that really fails is still an error.

## The manual Full Disk Access step

macOS denies a fresh clone's Terminal the paths the installer and Home Manager
activation write to. A real run on macOS 27.3.1 reached the installer and failed
creating `~/Library/Application Support/Firefox` with `Operation not permitted`
while a control directory in the same home was writable; granting the guest
Terminal Full Disk Access by hand, quitting and reopening Terminal, made the
same test succeed. That grant is a privacy setting only a human at the VM window
can make, and this workflow never pre-authorizes, bypasses or scripts it.

So the run does the part it can: it opens the guest's Terminal, types
`open 'x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles'`
into it, speaks and prints exactly **Enable Terminal Full Disk Access**, and
waits on the *host* terminal for the prompt `Enabled and reopened?` (default
no). Turn Terminal on in that list, quit Terminal, reopen it, then answer `y`.
A refusal, an empty answer or an end of input aborts the run before the
bootstrap is typed and before anything connects over SSH, so a clone that never
received the grant costs no further work. UTM accepting the keystrokes proves
neither that the pane opened nor that access was granted; the prompt is the only
claim about it, and it comes from you.

This step is per clone, not per template: a fresh clone starts with nothing
granted, so expect it on every run of `utm-macos-e2e run`.

## The interactive finish step

After `darwin-rebuild switch` succeeds, the installer checks out
`/Users/test/PersonalMonorepo` at the branch under test (a missing path is
cloned `--depth 1`, a matching checkout is reused untouched, anything else
aborts the run) and `exec`s
`/run/current-system/sw/bin/utm-test-finish <run-id>` in the same Terminal, so
`finish-setup` runs interactively in the session the bootstrap started in. Every
prompt there is answered by hand, in the VM window. The wrapper passes
`--no-reboot`, so the guest stays up for inspection instead of rebooting.

The test host deliberately omits the agenix secrets and the rclone sync (see the
host's `modules/test-configs/utm-macos-test.nix`), so **decline** both when
asked. Nothing on this host consumes them; accepting only forces the
rekey-and-rebuild detour that exists for machines carrying real secrets.

A dry run (`DARWIN_INSTALL_DRY_RUN=1`) prints the planned checkout state
(`absent`, `reuse` or `conflict:…`) and the wrapper invocation instead of
performing them, and still rejects an invalid run id, a non-refactor flake
directory and a conflicting checkout.

## Completion marker

The wrapper writes only into `/Users/test/utm-test-runs/<run-id>/`:

- `phase` — `setup-running`, then `setup-succeeded` or `setup-failed exit=<rc>`.
- `finish-setup.log` — everything `finish-setup` printed.
- `finish-setup.ok` — `run=<run-id>` and `completed=finish-setup`, written
  atomically (`tmp` file plus rename) **after** `finish-setup` returns 0, and
  removed at the start of a run with the same id.

So `finish-setup.ok` means "the interactive finish command ran to completion in
this run". The monitor reads it as success only when it also carries this run's
id and the guest's phases read `installer-succeeded` and `setup-succeeded`: a
marker never overrides a failed or unfinished phase, and a marker naming
another run is refused rather than believed. It does **not** mean the manual GUI
settings were verified, and it is never written on a bootstrap failure, a
checkout conflict, an interrupted or failed `finish-setup`, or a reboot. Neither
the marker nor the log carries a secret: the log is `finish-setup`'s own output,
which includes the public host key upload URL in the agenix branch and no key
material.

The same three paths are readable by hand from the host over an SSH connection
that pins the guest key the share published:

```sh
ssh -o StrictHostKeyChecking=yes -o UserKnownHostsFile=<per-run known_hosts> \
  test@<vm> 'cat utm-test-runs/<run-id>/phase; tail -n 20 utm-test-runs/<run-id>/finish-setup.log'
```

## Cleanup

`utm-macos-e2e run` removes its own per-run directories after a success; a
failure or `--keep-share` keeps them for diagnosis, and `utm-macos-e2e cleanup
--share-dir <path>` removes them later. Cleanup only ever removes the
`utm-macos-e2e.XXXXXX` share (which must carry its two-line run marker) and the
`ssh.XXXXXX` known_hosts directory (which must carry its single pinned entry)
directly under the workflow's own root, after checking ownership, private mode
and name shape, and it refuses — with nothing removed — anything else,
including a directory the user happens to own. Containment is decided on
physical paths, so a root or a directory named through an alias is still treated
as the directory it really is. Removing something already gone is a no-op.

## What the checks cover

`checks.utm-test-host` (fixture `tests/utm-test-host.nix`) asserts the host
evaluation — identity, no secrets, no nested Linux builder, the retained Home
Manager modules, both public keys, "nix-darwin manages no SSH server", and the
installed wrapper — then runs, without network or VM:

- the installer's existing normal-mode dry runs, plus an assert that no run
  output is produced without a run id;
- one install run with a mock `sudo` and the flake directory under test, which
  asserts the privileged rebuild is exactly `nix
  --extra-experimental-features 'nix-command flakes' run
  nix-darwin#darwin-rebuild -- switch --flake <reference>` for the selected
  branch, flake directory and host — the dry run prints the same command, and
  nothing is installed, rebuilt or activated because `sudo` never executes;
- UTM dry runs for a fresh checkout, an invalid run id, the wrong flake
  directory, a non-checkout path, a checkout on another branch and a matching
  checkout to reuse;
- the wrapper against a stubbed `finish-setup`: success (marker, phase, log,
  `--no-reboot`, no stray files), failure (exit status propagated, no marker, a
  stale marker from an earlier run removed), an invalid run id, and a missing
  checkout.

Everything host-side is covered by the `nix/scripts` flake instead:
`utm-macos-test-test` and `utm-macos-e2e-test`, both mocked, both part of that
flake's `agent-validate` aggregate. The end-to-end harness replays the share
readback through an aliased ancestor and through doubled and trailing
separators, and as another existing directory, a symlink leaf and a path that is
not there, checking that each refusal happens before the guest boots with
nothing removed; it also drives a share root that aliases or `..`-escapes into
`$HOME` and into a repository checkout. Bridged networking is covered from both
sides: an explicit interface with the default route never consulted, the
default-route interface itself, a loopback route, a missing route tool, an
unreadable route, a route that names no interface, an implausible interface
name, two and zero network interfaces, a refused configuration update, and a
readback that disagrees on mode and on interface. The manual Full Disk Access
step is covered from its own side: the order the guest is typed at (Terminal,
the fixed System Settings command, Terminal again, the bootstrap), the spoken
and printed five-word instruction, `--no-say`, and the accepted, refused, empty
and end-of-input answers to its confirmation — each refusal shown to leave the
bootstrap untyped and nothing connected. The endpoint record is
covered as stale, malformed, loopback, link-local, unspecified, addressless,
symlinked and half-written, together with the generated guest bootstrap's own
ordering, and the monitor's remote command is extracted from the recorded SSH
call and replayed by a real shell against fixture directories — with no
`finish-setup.log` at all — so a phase the guest already reported cannot be
mistaken for a transport failure. `finish-setup`'s own `--no-reboot`
behaviour, and the unchanged default reboot prompt, are covered by the
`nix/scripts` flake's `finish-setup-test` harness.
