# Shared groups and role contracts: design for review

## Purpose and scope

Define how automatically discovered system and Home Manager roles share typed settings in the mono-flake refactor. This design applies to `nix/mono-flake-refactor`, not the existing mono flake. It covers one Home Manager user per host; multi-user semantics are out of scope.

This is a design for review, not authorization to implement. Examples illustrate behavior and provisional names, not finalized Nix syntax.

## Roles and discovery

- Use import-tree in separate contexts: universal system roles, NixOS-only roles, Darwin-only roles, and Home Manager roles. Role declarations are automatically available without host imports.
- Exclude underscore-prefixed internal modules and directories from discovery. Consumers import these explicitly. Shared functionality used by multiple roles belongs in such modules rather than one role enabling another.
- Use flat `roles.<role>.enable` options in each module evaluation. Non-universal roles default disabled; universal foundations default enabled and may be disabled. Matching NixOS and Darwin role implementations share a name while remaining platform-specific. Home Manager has its own role namespace.
- Roles explicitly declare the shared groups they participate in. Unrelated settings are never merged merely because they have the same name.

## Shared-group contract

- Each shared group has a centrally defined typed schema. Roles opt in to named groups rather than defining their own competing schemas.
- An enabled participant can contribute any subset of a group's fields through its own role namespace. A host can also configure the shared group directly. Contributions from enabled participants and the shared path merge according to Nix module semantics.
- Both the shared path and each participating role's path expose the merged result. Different fields combine; conflicting definitions of the same scalar field fail unless Nix priorities explicitly resolve them. Lists and other types follow their declared Nix merge semantics; a group-level override may suppress lower-priority list definitions.
- A disabled role's contributions are ignored. A shared group is active if at least one of its declared participants is enabled, including a Home Manager participant. Group defaults apply only when active.
- Explicitly configuring a group with no enabled participant is an error, even if no role reads the value. Declaring the schema is not itself an activation or an explicit configuration.
- Home Manager roles receive only the groups they explicitly declare. System and Home Manager contributions to a shared group must merge into a common value visible through the shared and participating role paths. A Home Manager-only participant must be able to activate a group.

### Illustrative example

A system role contributes an address, a Home Manager role contributes a gateway, and a host can add another schema field directly. If both roles are enabled, all three paths see the merged values. If the Home Manager role is disabled, its gateway contribution is ignored. If neither is enabled and the host explicitly configures the group, evaluation must report an error.

Names and fields below show the contract; a real networking group should include only fields that its actual consumers need.

```nix
roles.fixedIp = {
  enable = true;
  networking.address = "192.0.2.10";
};

machine.networking.prefixLength = 24;

# In home.nix, if a Home Manager role actually participates in this group:
roles.example = {
  enable = true;
  networking.gateway = "192.0.2.1";
};
```

## Initial shared interfaces

- `roles.universalBase` owns identity and user settings, and participates in the shared-group mechanism. Hostname defaults to the machine directory name; user base defaults to `/Users` on Darwin and `/home` elsewhere. Both are overridable. The primary username is required where needed, not on bootstrap images that do not use the normal user foundation.
- The universal work-machine setting defaults false and is available to participating Home Manager roles. Firefox uses it to select its work-specific configuration.
- `machine.networking` carries network settings shared by consumers such as fixed-IP, RKE, staging RKE, virtual-machine, and keepalived roles. `roles.fixedIp` owns the behavior of enabling fixed-IP configuration, not exclusive ownership of shared network facts.
- Kubernetes cluster settings remain under `roles.rke`; keepalived's virtual router ID is role-specific while the shared load-balancer address belongs to the networking group. Apply shared groups to other domains where multiple roles actually need the same settings; networking is an example, not a special case.
- Exact group paths, field types, role declarations, and which settings are surfaced through each role must be frozen before parallel implementation. Names above are the agreed starting points, not a complete schema inventory.

## Evaluation boundaries and cycle rules

Nix evaluates system and Home Manager modules through related but distinct module evaluations. The shared-group bridge must preserve definitions and priorities across that boundary; copying already-merged values in both directions risks recursion or priority loss. A role should expose definitions separately from its merged readback, and the bridge must not treat readback as a fresh contribution.

Two explicit cycles were reproduced using the real NixOS/Home Manager integration:

1. A role's enablement depends on a group value, while the same role's enablement controls whether its contribution to that group exists.
2. A primary username determines which Home Manager user exists, while that username itself depends on a setting inside that same Home Manager user.

Therefore role activation must not depend on the shared group whose activation or contributions it controls, and primary-user identity must be established independently of the Home Manager user derived from it. Bootstrap images need their existing root-only exception; do not require a normal username or create duplicate Home Manager users there.

These restrictions prevent known direct cycles, but are not a proof that all indirect cycles are impossible. Detect or clearly report recursion and cover realistic configurations with evaluation tests.

## Proof-of-concept evidence and limits

- Host-run probe 062 demonstrated two system role aliases merging partial definitions and a Home Manager role activating and reading a host option.
- Probe 063 demonstrated conditional contributions, inactive-group detection, defaults, and conflict detection in a small module evaluation.
- Probe 064 used the real NixOS/Home Manager integration and demonstrated system and Home Manager contributions merging, plus either participant activating the group alone.
- Probes 065 and 066 demonstrated selected field-level `mkForce` and `mkDefault` behavior, including a Home Manager-origin `mkForce`. They do not prove every priority case or group-level behavior.
- Probe 069 independently reproduced the successful cross-boundary merge and the two recursion cases above. Its overall script exit was zero because it intentionally collected both successful and failing evaluations; the cyclic cases individually failed.
- A GLM proof explored group-level override behavior and Darwin integration, but used a minimal environment with `_module.check = false`. Its final bridge did not write Home Manager contributions back to the system group, so it does not by itself establish the full contract. A production design must combine the demonstrated cross-boundary approach with comprehensive checks and test against real NixOS and Darwin configurations without disabling option validation.
- Do not claim full equivalence, runtime correctness, all override-priority combinations, or Darwin support based solely on these probes.

## Bootstrap and Home Manager behavior

- Keep Home Manager conditional on a host having `home.nix`; preserve the bootstrap images' root Home Manager setup and existing state versions without creating a duplicate user.
- Move truly common shared Home Manager behavior into its universal role after inspecting actual consumers. The old desktop-terminal shared bundle is currently unused; the server bundle is live. Use judgment about what is worth retaining rather than enabling unused behavior everywhere.
- The update-config environment file is opt-in, disabled by default, and enabled for applicable non-server hosts. Create it only if absent so later user or update-tool edits survive. Preserve the existing default flake location during the separate-copy phase.

## Tests required before migration acceptance

Add automated, named cases for:

1. Central schema typing; explicit role/group registration; no accidental same-name sharing.
2. Partial contributions from multiple enabled roles and the direct shared path; identical readback from every participating path.
3. Disabled role contributions ignored; Home Manager-only participant; no Home Manager; defaults only with active participants; explicit shared input with no active participant fails.
4. Scalar conflicts and field-level and whole-group `mkDefault`/`mkForce` semantics, including lists and contributions from both system and Home Manager.
5. Independent primary username, bootstrap root exception, platform separation, and clear handling of known cyclic designs.
6. Actual NixOS and nix-darwin Home Manager integration with normal option checking enabled, and affected host evaluations. Report any system that cannot be evaluated or built rather than declaring success.

The temporary mono-flake validation script can later build supported hosts and existing checks on Big Boy Desktop. It is a functionality check, not a behavioral-equivalence proof.

## Parallel implementation boundary

First freeze the option paths, group schemas, declaration API, bridge semantics, and cycle restrictions in a committed foundation that other agents can use. Then parallelize role migrations, Home Manager roles, host migrations, and checks/documentation across non-overlapping file ownership. Agents start from detached committed HEAD and cannot see each other's uncommitted work; schedule integration and clean-tree staging explicitly. This coordination preserves one overall migration while allowing parallel work.
