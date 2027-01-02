# Mono-flake migration plan

## Goal

Convert `nix/mono-flake-refactor` to automatically discovered, option-configured roles in one coordinated change. Leave `nix/mono-flake` untouched and keep the copy separate until the user decides to switch. Preserve behavior except for the explicit changes below. Host builds and flake checks establish buildability, not behavioral equivalence.

This plan is for review. It is not approval to dispatch. Resolve the decisions at the end before producing the final implementation specification.

## Target architecture

- Add `import-tree` as a pinned flake input. Discover roles in separate universal, NixOS, Darwin, and Home Manager contexts. Never recursively discover packages, data, assets, or host-specific files as roles.
- Discover underscore-prefixed internal modules only through explicit imports from their consumers. Extract common functionality shared between roles into these internal modules; avoid role-to-role dependencies.
- Use flat `roles.<name>.enable` options. Ordinary roles default off; universal foundations default on and are overridable. Matching platform-specific implementations share a role name, but only the matching platform's implementation is loaded. Home Manager has a separate flat role namespace in each user evaluation.
- Ensure inactive roles do not force missing settings, unsupported packages, platform-only options, or secrets. Conditional imports currently based on `machine-config` must become option-controlled configuration without making `imports` depend on the module fixpoint.

## Host discovery and identity

- Keep host discovery under `machines/<system>/<host>/configuration.nix`. Validate each discovered host directory: allow only `configuration.nix`, optional `home.nix`, optional `hardware-configuration.nix`, and optional `disko.nix`; reject other files and subdirectories and report invalid entries together. Permit `values.nix` only if a temporary migration stage needs it, not in the final result.
- Automatically include the host's hardware and disk files when present, removing redundant host imports without changing those files' structures where possible. Preserve imports of upstream NixOS profiles and other legitimate non-role modules.
- Replace host `values.nix` and `internal-lib/values.nix` with typed module options. Universal identity and user options include a hostname defaulting to the host directory name, an overridable user base directory defaulting to `/Users` on Darwin and `/home` elsewhere, and a username required where used. Preserve devbox's explicit `nixos` hostname and existing hashed-password behavior.
- Move networking and Kubernetes settings into the consuming module options. A universal work-machine option defaults false and is passed into Home Manager; correct the current mismatch so work-macbook Firefox gets its work-specific extensions. Remove the unused `secretMachine` flag and replace AdGuard's switch with its role enable option.
- Inline production-cluster shared defaults into each applicable host: username, fixed-IP settings, gateway, nameservers, network prefix, load-balancer IP, router ID, and cluster name. Preserve each host's own address, interface, and primary-node setting. Remove the shared-default selector and shared-values file after all consumers are migrated.

## Shared configurations and Home Manager

- Convert useful shared configurations into roles. Retain bootstrap-image and homelab-node roles; retire the Linux desktop and Linux desktop terminal bundles, moving their actual behavior into appropriate roles and host options.
- Convert the shared UTM hardware and vda disk configurations into roles with their existing hard-coded settings. Permit multiple roles and let the module system report conflicting definitions. Existing host `disko.nix` files that import the shared vda layout need special care: do not leave unconditional imports that cause unintended disk configuration when the new role is disabled.
- Detect `home.nix` and make Home Manager available only for hosts that have it. Select system roles in `configuration.nix` and Home Manager roles in `home.nix`. Preserve each user's existing state version and special arguments, including the extra package set and `monoLib` where needed.
- Move genuinely common Home Manager shared configuration into its universal foundation; retire superfluous shared bundles. Review each setting against actual consumers rather than assuming all hosts already share the same features: the server bundle is used, but the desktop-terminal bundle is currently not imported.
- Add a top-level opt-in option for `.atils/update-config.env`, off by default and enabled for applicable non-server hosts. Create the file only when absent so later edits by the update tool or user survive. Its existing declarative template is currently unused; enabling this is an intentional behavior change.

## Bootstrap-image exception — proposed preservation

Both ISO hosts currently lack a primary username, bypass the normal universal system foundation, and explicitly wire root's Home Manager configuration. Preserve their existing root behavior and avoid introducing normal-user services or requirements. Their explicit root wiring may be retained or integrated into the new discovery mechanism, but it must not create duplicate Home Manager users. Confirm this exception before dispatch.

## Integration and checks

- Preserve host-specific configuration and platform-specific overrides, including Nvidia priority overrides, fixed-IP and keepalived conditions, RKE cluster/secret dependencies, and DNS differences between Linux and Darwin.
- Preserve external module and extra-package-set wiring where required. Review all `machine-config` consumers, including Home Manager Git and rclone fallback values, not only keys currently set in host values files.
- Update the `library-namespace` fixture in `flake.nix` when changing `internal-lib` parts or argument wiring. Preserve and update paths for the staging RKE helper and application-health fixture markers if files move. Keep the flake's existing checks and `checks.<system>.agent-validate` contract functional.
- Add focused automated coverage for discovery and platform isolation, role defaults and overrides, underscore exclusion, host-file validation and missing optional files, Home Manager presence and bootstrap root wiring, host option propagation, and production-cluster settings. Validate the affected flake using the implementation agent's standard validation command. User acceptance remains separate.
- A separate temporary validation script is being implemented in the scripts flake. When ready, run it on Big Boy Desktop against this copy: build supported hosts and checks in parallel, report unsupported targets as skips, and report actual failures. Builder detection cannot prove runtime equivalence or guarantee all dependencies are buildable.

## Cutover and path-sensitive behavior

Do not redirect existing hosts or GitOps during this migration. The copy currently contains update and comin paths pointing to `nix/mono-flake`; scripts and installation tooling outside the copy also refer to the original. Document this explicitly and plan a separate cutover when the user chooses to switch. Do not claim that deploying the copy automatically makes subsequent updates follow it.

## Dispatch strategy

- One coordinated implementation dispatch is the baseline because role options, host wiring, and shared modules overlap. The research was parallelized; implementation parallelism should be chosen only after defining stable interfaces and non-overlapping ownership.
- Before dispatch, turn this document and the research findings into a self-contained implementation specification. The implementation agent starts from committed HEAD and cannot see uncommitted plan files; carry all necessary details into the dispatch plan and ensure the copied flake is committed.
- Leave user review and acceptance testing to the user; stage validated changes for review and do not commit.

## Decisions to confirm

1. Preserve the bootstrap-image root Home Manager exception as proposed above?
2. Exactly which settings from the currently unused Home Manager desktop-terminal bundle should become universal, and which remain optional, given the goal of preserving existing host behavior?
3. Which non-server hosts should opt in to update-config pre-seeding, and should its default flake location point to the original during the separate-copy phase?
4. Should the broad implementation remain one coordinated dispatch, or should we agree interfaces and split non-overlapping parts into parallel dispatches with an integration step?

## Parallel-first dispatch proposal

The intent is to parallelize implementation aggressively, not only research, while making the integration boundaries explicit.

1. **Freeze shared contracts first.** Agree exact system and Home Manager role option names, identity and work-machine options, networking/Kubernetes interfaces, bootstrap behavior, discovery directory layout, and the integration baseline. This is the coordination gate; the independent migrations depend on it.
2. **Run disjoint implementation workstreams concurrently.** Candidate owners: (a) discovery, host-file validation, and system/Home Manager wiring; (b) universal and platform system roles plus internal shared modules; (c) server, networking, Kubernetes, and shared machine/hardware/disk roles; (d) Home Manager roles, universal configuration, and update-file creation; (e) host configuration/value migrations; (f) check fixtures and documentation. Further split independent role and host sets if contracts and file ownership allow. Each dispatch receives explicit paths, interfaces, behavior mappings, and acceptance criteria.
3. **Integrate explicitly.** Implementation agents start from detached HEAD and do not see uncommitted work or one another's changes. Independent branches cannot safely assume another branch's new code exists. Either commit an agreed shared foundation first and dispatch the parallel wave from that committed baseline, or give each agent fully specified compatible interfaces and integrate branches sequentially with an explicit conflict and validation strategy. User review and commits are required between staged batches where the staging tool requires a clean tree. Never overwrite one branch's work to resolve a collision silently.
4. **Validate per workstream and globally.** Each branch runs its feasible automated checks; cross-workstream checks that require other branches are integration gates, not a reason to invent missing implementations. After integration, run the full affected-flake validation and later run the temporary parallel host-build script on Big Boy Desktop. If partial branches cannot satisfy the existing all-host evaluation contract, decide an integration mechanism before dispatch rather than dispatching agents that cannot validate.

The exact wave partition and ownership depend on the research: host files, the central flake, and existing checks are shared touch points. Assign a single owner for each such file or schedule changes in separate waves. Preserve the user's preference for one coordinated migration even if its implementation uses multiple parallel branches.
