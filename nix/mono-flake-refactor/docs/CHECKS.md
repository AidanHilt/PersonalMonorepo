# nix/mono-flake — Checks

The `checks.<system>` set in detail: the `agent-validate` aggregate, the
per-fixture wiring, and what each fixture asserts. See
[IMPLEMENTERS.md](../IMPLEMENTERS.md) for the flake as a whole.

The aggregate is the `agent-validate` **attribute**, pointing at the
`aggregate-check` **derivation**. The attribute name is fixed by the
contract; the derivation name is deliberately different (the same convention
as `nix/scripts` and `nix/agentic-ai-stack`) so it is never confused with the
`agent-validate` script package from the scripts flake. It is an
empty-marker `runCommand` whose `buildInputs` are every fixture below, so
`nix build .#checks.<system>.agent-validate` builds — and thereby validates —
all of them.

`checks/default.nix` is `mkChecksForSystem`: it builds the per-system context
(`pkgs`, `lib`, this flake's root path, `hostReport`, `monoLib`, `allConfigs`,
the shared-group module, and the two `snippets.nix` extras) and hands it to one
file per fixture. `checks/snippets.nix` slices the embedded `staging-rke2.nix`
bodies back out for the two `staging-*` fixtures.

Every fixture is also exposed under its own attribute, so one can be debugged
directly with `nix build .#checks.<system>.<name>`:

- `host-evaluation` — forces evaluation of EVERY entry in
  `nixosConfigurations` and `darwinConfigurations` and writes a JSON report
  (`$out/hosts.json`) keyed by hostname whose values are each host's
  `config.system.build.toplevel.name`. Reading `.name` is what forces the
  host's complete module evaluation (option fixpoint, every imported module,
  every package reference), and a derivation's `name` is a plain string
  rather than a store path, so no host's toplevel output enters the build
  graph. In other words: every host is evaluated, no host is built.
- `library-namespace` — evaluates the assembled `monoLib` (see "The internal
  library namespace" in [IMPLEMENTERS.md](../IMPLEMENTERS.md)) and asserts,
  for every host, that both its system modules and each of its home-manager
  users received `monoLib` with the full discovered part set, that both still
  see `lib`'s core nixpkgs helpers with no flake-injected `mono` attribute, and
  that home-manager users still see their own `lib.hm`. It re-evaluates each
  host through the module system's own `extendModules` with a probe module and
  a `home-manager.sharedModules` entry, so the probe reads the real
  `specialArgs` and `home-manager.extraSpecialArgs` wiring rather than a
  re-declared copy of it; that costs an evaluation per host, never a build,
  and needs no live host. The part names are asserted against a literal list,
  so a part that stops being discovered, a stray file that becomes one, or a
  resurrected dead helper fails here. On mismatch the check `throw`s with the
  offending host and attribute, so the failure names itself instead of being a
  bare derivation failure. Otherwise it writes a JSON report (`$out`) of the
  discovered parts and the host names.
- `statix` — `statix check` over the complete mono-flake Nix source tree, not
  just the files a change happens to touch. The scaffolding templates are
  `nix/scripts` files, not mono-flake ones, so nothing here is excluded.
- `darwin-install-sh` — `bash -n` plus `shellcheck --shell=bash
  --severity=error` on `darwin-install.sh`, which has no other lint coverage.
  Coverage is deliberately limited: the script is `bash` and stays
  within what the Bash 3.2 that ships with macOS supports, so no zsh-specific
  codes are excluded any more. Only error-severity findings gate, and
  warning/style-level advice is not enforced. Its behaviour is covered by the
  `utm-test-host` fixture's dry runs and its one mock-`sudo` install run; the
  interactive flow still ends in a
  `darwin-rebuild` switch, which belongs to a real machine.
- `utm-test-host` — asserts the `utm-macos-test` host evaluates to what the VM
  test needs, then drives `darwin-install.sh` in dry-run mode and the test-only
  `utm-test-finish` wrapper against a stubbed `finish-setup`. The assertions
  (`tests/utm-test-host.nix`) run in evaluation: hostname, primary user, Home
  Manager wired to `test`, no `age.secrets`, no rclone agents, no SMB map,
  `nix.linux-builder` off with no GC daemon, the retained Home Manager modules
  (including the Darwin firefox `profiles.ini` rewrite ordered after
  `linkGeneration`),
  the git checkout path, the Hyperion and Big Boy Desktop public keys on the
  test user, nix-darwin leaving `/etc/ssh/sshd_config` alone while supplying
  `sshd_config.d` drop-ins (Remote Login stays the template's own server), the
  installed wrapper, and a fully evaluated `environment.systemPackages`.
  The dry runs (`DARWIN_INSTALL_DRY_RUN=1`, a mock `curl` that pins the GitHub
  API URL it is asked for, and `pkgs.jq`) cover the default
  `nix/mono-flake`/`main` reference, an explicit branch, the
  `nix/mono-flake-refactor` override with a slash-containing branch, and
  rejection of a branch or flake directory that would corrupt the URL; with
  `DARWIN_INSTALL_UTM_RUN_ID` set they also cover a fresh checkout, an invalid
  run id, the wrong flake directory, a non-checkout path, a checkout on another
  branch (both via `pkgs.git`), and a matching checkout to reuse. One further
  run goes through the install path itself with `sudo` mocked, asserting the
  privileged call is exactly `nix --extra-experimental-features 'nix-command
  flakes' run nix-darwin#darwin-rebuild -- switch --flake <reference>`, which
  the dry run also prints; the mock `sudo` never executes, so nothing is
  installed or activated. The wrapper
  then runs against a stubbed `finish-setup`: success (marker, phase, log,
  `--no-reboot`, no stray files), failure (exit status propagated, no marker, a
  stale marker from an earlier run removed), an invalid run id, and a missing
  checkout. Nothing is installed, fetched from GitHub, synced or activated, and
  no VM, SSH connection or GUI is involved — see
  [UTM-TESTING.md](UTM-TESTING.md).
- `lua-config` — `stylua --check` plus `luacheck --no-color` over
  `modules/home-manager/config-files`, which today holds only
  `hammerspoon-init.lua`. Nothing else in this flake (or `nix/scripts`) lints
  Lua, and because the file is flake-owned, `agent-validate` suppresses its
  legacy `luacheck` check entirely — this fixture is what replaces it.
  `stylua --check` is read-only on purpose: reformatting is the `lua`
  `FORMAT` profile's job in `nix/scripts`' `agent-format`, so a stale
  formatting here fails the check rather than being silently rewritten. The
  `.luacheckrc` at this flake's root configures luacheck: it selects
  `std = "lua54"`, pins `max_line_length = 120` to match the `column_width`
  stylua is given here (so the two tools cannot disagree about line length),
  and declares the Hammerspoon-injected `hs` global read-only for the one file
  that needs it. `stylua.toml`, alongside it, is what supplies that
  `column_width` and the rest of the formatter profile (`indent_type =
  "Spaces"`, `indent_width = 2`) — without it stylua would fall back to its
  tab-indented defaults, which is the same file the `lua` `FORMAT` profile in
  `nix/scripts`' `agent-format` picks up. Keep it tracked: it is what makes the
  fixture and the formatter agree.
- `staging-application-health` — runs the staging cluster's ArgoCD
  `Application` health customization against stub Applications: an annotated
  child's reported health reaches its parent, an unannotated one reports
  `Healthy` and keeps its own status. The body is Lua embedded in the
  bootstrap-manifest string in
  `modules/roles/nixos/server/staging-rke2.nix`, so nothing else in this flake
  (or `nix/scripts`) would ever run it; `checks/snippets.nix`'s
  `stagingApplicationHealthLua` slices it back out between the
  `application-health: begin`/`end` comment markers that file carries. The
  indentation of the manifest is left in place, since Lua ignores it — that is
  also why the whole body is indented to the YAML block's column in that file.
- `staging-rke2-helper-status` — runs the staging cluster's helper `status`
  classification, which `nix/scripts`' `staging-cluster-teardown` asks before a
  kubeconfig or its backup gate: `absent` (server not up, no leftover rke2
  process, neither data directory present), `present` (server up, or on its way
  up or down), `incomplete` (everything else). The body is shell embedded in the
  helper script in `modules/roles/nixos/server/staging-rke2.nix`, where nothing
  else in this flake (or `nix/scripts`) would ever run it; `checks/snippets.nix`'s
  `stagingRke2HelperStatus` slices it back out between the `rke2-status:
  begin`/`end` comment markers, and the fixture runs it against stub
  `systemctl`/`pgrep` binaries and fixture directories. It takes its service
  name, both data-directory paths and its `pgrep` as arguments for exactly that
  reason. The one case a Nix build has and the host's root run does not — a
  directory this user may not search — is skipped where the lock does not hold.
- `shared-groups-system` and `shared-groups-integration` — evaluate the
  shared-group foundation (`tests/`, see "Shared groups" in
  [IMPLEMENTERS.md](../IMPLEMENTERS.md)) and report the
  case names each exercised. Every case
  is an in-evaluation module-system assertion, so a failing case `throw`s with
  the case name and the expected and actual values instead of surfacing as a
  bare derivation failure; no host is built and nothing is deployed. Home
  Manager cases run inside a real `nixosSystem` and a real `darwinSystem` with
  option checking left on. A genuine indirect cycle between a role's activation
  and its own group cannot be evaluated without aborting the whole evaluation,
  so the cyclic designs are covered by their supported alternatives only.
- `migrated-home` — evaluates the migrated Home Manager roles (see "Migrated
  Home Manager roles" in [IMPLEMENTERS.md](../IMPLEMENTERS.md)) in a real
  `nixosSystem` and a real `darwinSystem` with option checking left on,
  compares each role with the old module it replaces, checks the Darwin firefox
  `profiles.ini` rewrite is ordered after `linkGeneration`, and runs the
  `updateConfig` activation block against a temporary home: an absent file is
  seeded, an existing one is preserved, and a dry run writes nothing.
- `helmfmt` — `pkgs.local.helmfmt`. Only the hosts that install the
  `personal-development` role realize it, so this fixture is what actually
  fetches the pinned upstream release tarball, and therefore what verifies its
  per-system hash. Those checksums are upstream's own published release
  checksums, re-fetched whenever `version` in `modules/packages/helmfmt.nix` is
  bumped.

These are explicit fixtures, not a discovery framework: adding a check means
adding `checks/<name>.nix` and an attribute to `fixtureChecks` in
`checks/default.nix`. Every fixture touches
`$out` only on success, so a failing tool fails the check, and the aggregate
stays lazy/acyclic because `fixtureChecks` never references `checks` or
`aggregate-check`.
