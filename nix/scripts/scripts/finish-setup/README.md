# finish-setup

Interactive post-install steps for a freshly bootstrapped Mac: optional agenix
secret setup, optional rclone sync, wallpaper and login-item prompts, a Firefox
launch that is expected to fail, and a final reboot prompt.

Run it in a Terminal window on the installed host, as the configured user, with
`PERSONAL_MONOREPO_LOCATION` set (that is the `require_monorepo` check): the
agenix branch pulls and rebuilds `$PERSONAL_MONOREPO_LOCATION/nix/mono-flake`.

## Options

- `--no-reboot` — end the script after the Firefox step without prompting for
  and issuing a reboot. Every other prompt still runs interactively. The
  default flow is unchanged: it asks, and reboots only when the answer is
  `y`.

The flag exists for a test machine that must stay up so it can be inspected
over SSH after setup — see
[`nix/mono-flake-refactor/docs/UTM-TESTING.md`](../../../mono-flake-refactor/docs/UTM-TESTING.md).

## Test harness

`test.sh` is the flake's `finish-setup-test` check. It runs the built script
against a throwaway `HOME` and monorepo path with `sudo`, `curl`, `git`,
`darwin-rebuild`, `rclone`, `open`, `sleep` and `reboot` replaced by logging
stubs on `PATH`, so it asserts on the real control flow without rebooting,
touching the network or opening a GUI.
