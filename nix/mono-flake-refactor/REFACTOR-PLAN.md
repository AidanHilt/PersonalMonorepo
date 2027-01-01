# Mono-flake refactor: rough plan

## Goal and scope

Refactor the sibling copy at `nix/mono-flake-refactor` in one larger change. Preserve host behavior except for the intentional changes below. Leave `nix/mono-flake` untouched; the copy remains separate until the user decides to switch. No synchronization with the original is planned during the refactor.

## Discovery and composition

- Use import-tree for recursive, context-specific role discovery without converting the flake to flake-parts. Load universal roles on both system types, NixOS roles only on NixOS, Darwin roles only on Darwin, and Home Manager roles in Home Manager evaluations.
- Automatically discovered roles expose options and do not require host imports. Use a flat `roles` namespace, separate from built-in options; matching platform-specific roles share an option name. Home Manager has its own flat role namespace per user.
- Ordinary roles default disabled. Universal foundations default enabled and can be explicitly disabled.
- Shared functionality between roles belongs in underscore-prefixed internal modules, explicitly imported by their consumers; do not compose roles by enabling other roles. Exclude underscore-prefixed paths from automatic discovery.
- Exclude data, package derivations, and configuration assets from module discovery.

## Hosts and identity

- Select system roles in a host's `configuration.nix` and Home Manager roles in its `home.nix`. Enable Home Manager only when the host has `home.nix`.
- Discover the host's `hardware-configuration.nix` and `disko.nix` automatically when present, preserving their file structures if possible. Either may be absent.
- Permit `configuration.nix`, `home.nix`, `hardware-configuration.nix`, and `disko.nix` in host directories; temporarily permit `values.nix` during migration. Reject other files and subdirectories, reporting all invalid entries together.
- Replace per-host `values.nix` with module options configured directly by the host. Move relevant default computation out of the internal library into the universal module: hostname defaults to the machine directory name and the user base directory defaults to `/Users` on Darwin and `/home` elsewhere, both overridable. Require the primary username where needed. Identity and user settings belong to universal configuration.
- Move networking and Kubernetes values into the options of their respective modules. Keep a universal work-machine option defaulting to false, pass it to Home Manager, and correct Firefox's current mismatch between `work` and `workMachine`. Remove the unused secret-machine flag. Replace the AdGuard switch with the AdGuard role's enable option.

## Shared configurations

- Treat useful shared configurations as roles rather than a separate shared-config category. Retain bootstrap-image and homelab-node as meaningful roles. Retire the Linux desktop and Linux desktop terminal bundles, relocating their settings to appropriate roles or host configuration.
- Move common Home Manager shared configuration into its universal role and retire superfluous shared bundles. The `.atils/update-config.env` file is an exception: control it through a top-level option, disabled by default and enabled for applicable non-server hosts.
- Turn shared hardware and disk configurations into roles while preserving their hard-coded settings. Permit multiple hardware or disk roles; let Nix report conflicting definitions.
- Remove the shared defaults selector. Move production-cluster values into each applicable host configuration: username, fixed-IP networking, gateway, nameserver, prefix, load-balancer IP, virtual router ID, and cluster name. Preserve host-specific addresses and interfaces.

## Validation and handoff

- Review current imports and consumers before converting them, including conditional imports and Home Manager wiring, so all existing behavior is accounted for.
- Validate discovery, default and explicit enablement, platform isolation, host-file errors, Home Manager presence detection, and the identified behavior changes. Compare affected host configurations against the original as far as practical and report validation limits.
- Leave acceptance testing and the decision to switch to the user. Do not commit on the user's behalf.

## Planning notes

This is a rough architecture plan, not a fully researched implementation specification. Resolve concrete file mappings, option names, migration ordering within the larger change, and validation details before dispatch. In particular, verify the exact intended top-level Home Manager update-config option location and preserve behavior when untangling existing bundles.
