# linux-builder-clean

Reclaims disk space from the nix-darwin `linux-builder` VM on macOS.

`linux-builder` runs on a **persistent** disk image
(`ephemeral = false` in `nix/mono-flake/modules/roles/darwin/personal.nix`),
so its 120 GB `nixos.qcow2` is never recreated on its own and the Nix store
inside it grows until the host disk fills up. This script is the maintenance
half of that trade-off: garbage-collect inside the running VM, or throw the
VM away entirely and let it rebuild.

## Usage

```sh
sudo linux-builder-clean                  # in-VM GC, delete all old generations
sudo linux-builder-clean --keep 7         # in-VM GC, keep the last 7 days
sudo linux-builder-clean --reset          # wipe the VM's disk image and restart it
sudo linux-builder-clean --reset --dry-run # print every step, change nothing
```

`--reset` and `--keep` are mutually exclusive (`--reset` discards the whole
in-VM store, so a retention window is meaningless); `--keep` requires a whole
number of days. `--dry-run` prints each command instead of running it and
skips the root check, so it is usable unprivileged.

Exit codes: `0` success (including "this machine has no linux-builder"),
`1` a step failed, `2` bad arguments.

## Modes

- **Default: garbage-collect inside the VM.** Equivalent to
  `ssh linux-builder -- nix-collect-garbage -d`, or with
  `--delete-older-than <N>d` when `--keep` is given. This is the safe,
  routine mode: it frees space without touching the image or the VM's
  running state, and the next build just rebuilds whatever it needs.
- **`--reset`: throw the VM away.** Stops the builder
  (`launchctl bootout system/org.nixos.linux-builder`), waits for it to
  actually leave the system domain, deletes
  `/var/lib/linux-builder/nixos.qcow2` (reporting the reclaimed size), then
  bootstraps the daemon again from its installed plist. Because the daemon
  has `KeepAlive = true`, it comes straight back and the relaunched daemon
  creates a fresh image; the script then waits up to ~5 minutes for the new
  VM to answer ssh and only *warns* if it doesn't, since the next build
  rebuilds it anyway. Everything inside the old VM is lost — this is the
  fallback for when GC alone is not enough.

Both modes are no-ops on machines without linux-builder: if
`/Library/LaunchDaemons/org.nixos.linux-builder.plist` is missing (e.g. a
work-flavor host, which never imports `personal.nix`), the script reports
"nothing to do" and exits `0` rather than failing a timer that cannot apply
there.

## Why root

Every mode goes through `ssh linux-builder`, which authenticates with
`/etc/nix/builder_ed25519` — installed root-only. `--reset` additionally
drives launchd's *system* domain and deletes a root-owned file. That root
requirement is also why the scheduled run is a **system** launchd daemon
rather than a per-user agent.

## What nix-darwin actually installs

Verified against nix-darwin rev
[`d31953cf55f9027a56e9be938daf5db8c5655663`](https://github.com/nix-darwin/nix-darwin/blob/d31953cf55f9027a56e9be938daf5db8c5655663/modules/nix/linux-builder.nix)
(`modules/nix/linux-builder.nix`), which is what the script's assumptions are
based on:

- A **system** launchd daemon, label `org.nixos.linux-builder`, plist at
  `/Library/LaunchDaemons/org.nixos.linux-builder.plist`, with
  `KeepAlive = true`, `RunAtLoad = true`, and
  `WorkingDirectory = /var/lib/linux-builder`.
- ssh access via the system-wide
  `/etc/ssh/ssh_config.d/100-linux-builder.conf`: `Host linux-builder`
  (`User builder`, `Hostname localhost`, `Port 31022`,
  `IdentityFile /etc/nix/builder_ed25519`) — hence plain
  `ssh linux-builder`.
- The disk image is `/var/lib/linux-builder/nixos.qcow2`, created by the
  `run-nixos-vm` invocation through `NIX_DISK_IMAGE`.
- Inside the VM the `builder` user has no sudo but *is* listed in
  `nix.settings.trusted-users`, so `nix-collect-garbage` runs there without
  sudo.
- `KeepAlive = true` means a booted-out daemon relaunches immediately, and a
  relaunched daemon builds its image from scratch rather than reusing one.

The script hardcodes those paths and the `linux-builder` ssh alias; if
nix-darwin ever changes them, this is the file to revisit. There are no
`${PKG_...}`/`${EXE_...}` runtime dependencies: `ssh`, `launchctl`, `id`,
`rm`, `du`, `cut` and `sleep` are all host system binaries, so the package
has an empty `runtimeInputs` and the scheduled daemon must set `PATH`
explicitly.

## Scheduled run

`nix/mono-flake/modules/roles/darwin/personal.nix` installs this script as a
weekly system launchd daemon, `org.nixos.linux-builder-gc`: every **Sunday at
03:00** local time, default (GC) mode, logging to
`/var/log/linux-builder-gc.log` and `/var/log/linux-builder-gc.log.error`.
Weekly is the intent — the image grows on the order of weeks, not hours, and
a full in-VM GC is expensive enough (it walks the whole store) that running
it more often would just be churn. Because launchd coalesces missed calendar
intervals, a Mac that is asleep at 03:00 runs the job on next wake instead of
skipping it.

The schedule is a separate decision from `--reset`: the timer only ever runs
the GC mode. Resetting stays a deliberate, manual `sudo linux-builder-clean
--reset`, since it destroys the VM.
