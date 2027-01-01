# UTM macOS test VM

`machines/aarch64-darwin/utm-macos-test` exists so the personal-Mac
configuration can be exercised on a disposable guest instead of a second
physical machine. This document covers the **guest-side** workflow: what must
be prepared by hand in the template, how a run is started, what the interactive
finish step does, and what its completion marker does and does not mean.

Creating, starting and destroying the VM is host-side orchestration and is not
part of this flake — from the agent sandbox it goes through the host command
handoff (`agent-command-suggest` / `agent-command-run`), never a direct SSH call.

## Template preparation (manual, once)

The template has no Nix, no Homebrew and no repository checkout, and Nix cannot
grant access before it runs, so these are template settings, not configuration:

1. A user named `test` (the host's `machine-config.username`) with a password.
2. Auto-login for `test`, so the desktop session exists without anyone typing
   the password — the bootstrap expects to run in a logged-in GUI Terminal.
3. **Remote Login** enabled in Sharing. nix-darwin in this flake installs no
   replacement SSH server: it only drops `sshd_config.d` fragments (host keys,
   authorized keys) and leaves `/etc/ssh/sshd_config` alone, so the server
   Remote Login starts stays the template's own and the bootstrap neither
   replaces nor weakens it. `checks.utm-test-host` asserts both halves of that.
4. The Hyperion and Big Boy Desktop public keys in
   `~test/.ssh/authorized_keys`, so the guest is reachable over SSH before and
   during the bootstrap. After activation, `modules/roles/universal/universal-base.nix`
   installs the same key set for the configured user, which
   `checks.utm-test-host` also asserts.

No private key, token or password belongs in the guest, in the run directory, or
in this repository.

## Starting a run

In a Terminal window inside the logged-in guest, fetch the installer from the
branch under test and run it in UTM test-run mode:

```sh
RUN_ID="utm-$(date -u +%Y%m%dT%H%M%SZ)"
curl -fsSL "https://raw.githubusercontent.com/AidanHilt/PersonalMonorepo/<branch>/nix/mono-flake-refactor/darwin-install.sh" |
  DARWIN_INSTALL_UTM_RUN_ID="$RUN_ID" bash -s -- <branch> nix/mono-flake-refactor
```

With a checkout already on the guest, `bash nix/mono-flake-refactor/darwin-install.sh`
works the same way as long as `DARWIN_INSTALL_UTM_RUN_ID` is exported.

Test-run mode is opt-in and only active when all three are given:

- `DARWIN_INSTALL_UTM_RUN_ID` — a 1-64 character identifier of `[A-Za-z0-9._-]`
  that names this run. Reuse of an id from an earlier run is exactly what the
  wrapper's stale-marker clearing handles; a fresh id per run keeps the
  monitorable state separate.
- The branch positional (default `main`).
- `nix/mono-flake-refactor` as the flake directory — a UTM run against any
  other flake directory is refused, so the workflow cannot be triggered against
  a normal install by accident.

Without `DARWIN_INSTALL_UTM_RUN_ID` the installer behaves exactly as before: it
selects a host from the GitHub listing, switches to it, and prints the
"open a new terminal and run `finish-setup`" reminder.

With it, the installer additionally, **after** a successful
`darwin-rebuild switch`:

1. Re-checks `/Users/test/PersonalMonorepo` (the same path
   `PERSONAL_MONOREPO_LOCATION` points at). A missing path is cloned at the
   selected branch (`--depth 1`); an existing checkout already on that branch is
   reused untouched; anything else — a directory that is not a Git checkout, or
   one on a different branch — aborts the run with an explicit error rather than
   modifying unrelated data.
2. `exec`s `/run/current-system/sw/bin/utm-test-finish <run-id>` in the same
   Terminal, so the interactive finish step starts in the session the bootstrap
   ran in, with the freshly activated profile on `PATH`.

A dry run (`DARWIN_INSTALL_DRY_RUN=1`) prints the planned checkout state
(`absent`, `reuse` or `conflict:…`) and the wrapper invocation instead of
performing them, and still rejects an invalid run id, a non-refactor flake
directory and a conflicting checkout.

## The interactive finish step

`finish-setup` runs interactively in that Terminal; every prompt is answered by
hand. The wrapper passes `--no-reboot`, so the VM stays up for inspection
instead of rebooting at the end; all other prompts behave as on a real machine.

The test host deliberately omits the agenix secrets and the rclone sync (see the
host's `modules/test-configs/utm-macos-test.nix`), so **decline** both when
asked. Nothing on this host consumes them; accepting only forces the
rekey-and-rebuild detour that exists for machines carrying real secrets.

## Completion marker

The wrapper writes only into `/Users/test/utm-test-runs/<run-id>/`:

- `phase` — `setup-running`, then `setup-succeeded` or `setup-failed exit=<rc>`.
- `finish-setup.log` — everything `finish-setup` printed.
- `finish-setup.ok` — the success marker, written atomically (`tmp` file plus
  rename in the same directory) **after** `finish-setup` returns 0, and
  removed at the start of a run with the same id.

So `finish-setup.ok` means "the interactive finish command ran to completion in
this run". It does **not** mean the manual GUI settings were verified, and it is
never written on a bootstrap failure, a checkout conflict, an interrupted or
failed `finish-setup`, or a reboot. Neither the marker nor the log carries a
secret: the log is `finish-setup`'s own output, which includes the public host
key upload URL in the agenix branch and no key material.

Monitoring from the host is plain SSH:

```sh
ssh test@<vm> 'cat utm-test-runs/<run-id>/phase; tail -n 20 utm-test-runs/<run-id>/finish-setup.log'
```

## What the checks cover

`checks.utm-test-host` (fixture `tests/utm-test-host.nix`) asserts the host
evaluation — identity, no secrets, no nested Linux builder, the retained Home
Manager modules, both public keys, "nix-darwin manages no SSH server", and the
installed wrapper — then runs, without network or VM:

- the installer's existing normal-mode dry runs, plus an assert that no run
  output is produced without a run id;
- UTM dry runs for a fresh checkout, an invalid run id, the wrong flake
  directory, a non-checkout path, a checkout on another branch and a matching
  checkout to reuse;
- the wrapper against a stubbed `finish-setup`: success (marker, phase, log,
  `--no-reboot`, no stray files), failure (exit status propagated, no marker, a
  stale marker from an earlier run removed), an invalid run id, and a missing
  checkout.

`finish-setup`'s own `--no-reboot` behaviour, and the unchanged default reboot
prompt, are covered by the `nix/scripts` flake's `finish-setup-test` harness.
