# nix/scripts — Implementers

A flake of roughly 90 bash/go utility scripts used across this repository,
mostly organized into prefix groups (e.g. `app-creator/`, `argocd/`,
`context/`, `helm/`, `mono-flake/`, `nixos/`, `scripts/`, `system-tasks/`,
`vault/`, `agent/`), plus shared libs under `libs/` and a handful of
standalone top-level tools (e.g. `kommit`, `tg`).

See the [root IMPLEMENTERS.md](../../IMPLEMENTERS.md) for the repo-wide
convention and architecture overview.

## Overview

`flake.nix` auto-discovers every directory under `scripts/` (one level of
grouping at most) and turns each leaf into a package, a shellcheck check,
or interactive-shell glue, based on which single file it contains. An
unrecognized directory (none of `go.mod`, `run.sh`, `lib.sh`,
`source.sh`, and not itself a group of such directories) makes flake
evaluation `throw`, naming the offending path, and breaks the *entire*
flake, not just that one package. Nested groups (a group inside a group)
are not supported and also throw.

Every name — script, Go package, lib, source function, and group — must
be globally unique across all of `scripts/`, regardless of nesting; a
name collision (e.g. a lib named the same as a group) throws, naming
both colliding paths.

## Directory layout

- `scripts/<name>/` — a standalone script/lib/function/Go package at the
  top level.
- `scripts/<group>/<name>/` — a script/lib/function/Go package that is a
  member of `<group>`. A directory counts as a group when it contains no
  marker file itself, only further script/lib/function/Go-package
  directories; grouping is one level deep only. Names are always the
  leaf directory name, never prefixed by the group (e.g. the lib at
  `scripts/agent/agent-plan-classify/` is addressed as
  `agent-plan-classify`, not `agent/agent-plan-classify`).
- **Placement convention**: a script or lib belongs in a group only when
  its name actually starts with that group's prefix (e.g.
  `vault-initialize` belongs in `vault/` because it's prefixed
  `vault-`). Libs that aren't a prefix match for any group — i.e. most
  shared/general-purpose libs — live in `scripts/libs/` instead (e.g.
  `args-and-help`, `printing-and-output`, `env-checks`). Never place a
  lib by who happens to use it; place it by whether its own name shares
  a group's prefix.
- `tests/` next to `flake.nix`, not under `scripts/` — the flake's own
  tests for things that are not a leaf's behaviour: today one file,
  `tests/assemble-script.nix`, holding the cases
  for the exported `lib.assembleScript` interface (see "Exported assembler"
  below), plus `tests/fixtures/` for the custom library directories those
  cases read. Nothing here is discovered as a script, so it never becomes a
  package, group, devShell, or overlay entry.
- Per-script `README.md` files are optional and uncommon; only a couple
  of scripts (e.g. `agent-stage`, `sync-cog-packages`) currently have
  one.

## How it works

- **Classification** (`flake.nix`'s `classifyDir`): `go.mod` → Go
  package; else `run.sh` → shell script; else `lib.sh` → lib; else
  `source.sh` → source function; else (no marker file) → group, whose
  immediate children are classified the same way (one level only — a
  group's child that is itself a group throws).
- **Groups**: a group with at least one runnable script (`run.sh` or
  `go.mod`) member gets a `packages.<group>` bundle (a `symlinkJoin` of
  just that group's packages), plus `devShells.<group>` and
  `overlays.default`'s `ahilt-scripts.<group>`. A group made up only of
  libs and/or source functions (e.g. `libs/`) emits no bundle/devShell/
  overlay entry — there's nothing runnable to bundle. Group bundles are
  excluded from `checks` (only individual packages, lib/source
  shellcheck checks, optional test harnesses and the aggregate run
  there) and from the overlay's `all`.
  `nix run` does **not** work on a group (a `symlinkJoin` isn't an
  app) — use `nix shell .#<group>` or `nix develop .#<group>` instead.
  Libs are addressed globally by directory name via `#include <name>`,
  regardless of which group (if any) they live in.
- **Flake outputs recap**: `packages.<name>` per script/lib-less package
  (leaf) plus `packages.<group>` per group with packages, plus `all`
  (every leaf, no groups) and `default` (= `all`); `checks` (every leaf
  package, plus shellcheck of every `lib.sh` and `source.sh`, plus every
  optional `<name>-test` harness, plus the `agent-validate` aggregate
  described below — group bundles excluded); `devShells.<name>` and
  `devShells.<group>` (that
  one package, or that group's packages) plus `devShells.default`
  (every leaf package plus `go`, `shellcheck`, `nix-update`); and
  `overlays.default`, which exposes every leaf package and every group
  bundle under `pkgs.ahilt-scripts.<name>` / `pkgs.ahilt-scripts.<group>`
  (deliberately excluding `all`, which stays a packaging convenience
  only, not part of the global package set). `source.sh` functions are
  also concatenated (verbatim, no `#include` support) into the
  top-level `interactiveShellInit` output, regardless of grouping.
  `lib.assembleScript` is the one system-independent function output
  (see "Exported assembler" below).
- **`#include` inlining**: a `run.sh` (or `lib.sh`) may contain
  `#include <lib-name>` lines — a whole line starting at column 0
  (optionally followed by trailing whitespace; no leading whitespace and
  no `# ` comment prefix, so prose like `# Usage: #include foo` inside
  an ordinary comment does not match). At build time, `assembleScript`
  (`flake.nix`) resolves the transitive closure of a script's
  `#include`s via a post-order depth-first walk: each included lib's own
  `#include`s are resolved first (dependencies before dependents), then
  its text is concatenated, in that dependency-first order, before the
  `run.sh` text, then handed to `writeShellApplication`. Includes are
  **transitive** — if lib A itself `#include`s lib B, a script that
  includes only A automatically gets B too; it does not need to declare
  `#include B` itself. Each lib is emitted at most once per script no
  matter how many times (directly or transitively) it's included, so
  redundant includes are harmless. Function definitions are
  order-independent in bash, but top-level statements in a lib (if any
  slip in despite the "functions only" rule below) rely on this
  dependency-first order to run before whatever depends on them.
  `assembleScript` also throws on: an include cycle (names the full
  cycle path), a missing lib (names the includer and the missing name),
  and a duplicate function definition (names the function and both
  sources, e.g. the script vs. an included lib, or two included libs).
  The duplicate-function check is a best-effort column-0 text scan
  (`parseFunctionNames`, matching `name()` or `function name` with no
  leading whitespace) — indented or conditionally-defined functions
  aren't reliably detected, and a column-0 line inside a heredoc can
  even false-positive as a function definition.
- **Exported assembler**: `assembleScript` is also the flake output
  `lib.assembleScript`, documented for consumers in
  [README.md](README.md#assembling-script-text-from-another-flake). Its
  signature is `{ name, text, customLibraryDir ? null }`, where `text` is
  the script text to assemble (the flake's own call sites pass the leaf's
  `run.sh` / `test.sh` text read through `readDirScriptOfKind` /
  `readFile`) and the optional `customLibraryDir` adds a directory of
  extra libs, laid out like `scripts/libs/` — one subdirectory per lib,
  each with a `lib.sh` (`discoverLibraryDir`, which ignores
  non-directory entries and throws for a subdirectory without a
  `lib.sh`). Custom libs are merged into `libByName` for that call only,
  as `{ dir }` entries, so they are read (and `./`-rewritten) by the same
  `readDirScriptOfKind "lib.sh"` path as built-in libs, and a
  built-in include keeps working unchanged when the argument is absent.
  A custom name that already exists as a built-in lib throws, naming both
  directories, rather than overriding it; `builtins.seq librarySet` in
  the function body forces that validation (and custom-directory
  discovery) even when the text includes nothing. The export is the same
  function the flake builds its own packages with, so there is no second
  implementation to keep in step — and no `pkgs` argument, which is why
  `${PKG_...}` / `${EXE_...}` substitution (below) stays a separate
  step the consumer runs.
- **`./` rewrite** (`rewriteLocalPaths`): if a script directory contains
  files besides its one classified file (e.g. this one has `run.sh` +
  `run.sh.tmpl`), that dir's script text is rewritten so every `./`
  that starts a path token becomes the directory's Nix store path
  before the package is built — specifically, every occurrence of
  `./` immediately preceded by a newline, space, tab, `"`, `'`, `(`, or
  `=` (i.e. the start of a path-looking token), not a bare
  string-replace of every `./` substring. This lets a `run.sh`
  reference a sibling file (e.g. a template) at a path that resolves
  correctly from the built package, while leaving `../foo` (which
  contains `./` but not as a token start) untouched. It also means
  scripts in such directories must avoid any unintended `./` occurring
  right after one of those characters. A sibling `test.sh` deliberately
  does **not** count as such an extra file, so adding a test harness can
  never switch the rewrite on and silently change a script's production
  text (see "Optional `test.sh` harnesses" below).
- **Optional `test.sh` harnesses**: any leaf directory — a `run.sh`
  script, a Go package, a `lib.sh`, or a `source.sh` — may additionally
  contain a `test.sh`. It is *not* one of the classified kinds
  (`classifyDir` ignores it), so it never changes a leaf's kind, package,
  group bundle, devShell, or overlay entry; it only opts that leaf into an
  extra `checks.<name>-test` check (`hasTest` on the discovered entry).
  The harness text is read verbatim (no `./` rewrite — point at fixtures
  through `SCRIPT_SOURCE_DIR` instead), assembled with `assembleScript`
  (so `#include` works, including transitively), substituted with
  `substitutePackages` (so `${PKG_...}`/`${EXE_...}` placeholders work),
  and built with `writeShellApplication`, so it is shellchecked at build
  time like any other script. The check then runs it once, from a
  writable sandbox working directory with writable `HOME`/`TMPDIR` and no
  network access, with three environment variables:
  - `SCRIPT_SOURCE_DIR` — the absolute store path of the leaf's own
    source directory (always set).
  - `SCRIPT_PACKAGE` — the built `leaves.<name>` package path for runnable
    (`run.sh`/Go) leaves, and the empty string for `lib.sh`/`source.sh`
    leaves, which have no package.
  - `SCRIPT_UNDER_TEST` — the build the harness should exercise: normally
    the same package as `SCRIPT_PACKAGE`, but a leaf whose harness has to
    control the external processes its script runs gets a BUILD-TIME
    variant instead (`harnessStubsFor`/`startAgentHarnessStubs` in
    `flake.nix`, today only `start-agent`, whose one external process is
    `nix`). That variant is the leaf's own assembled text with some
    `${PKG_...}`/`${EXE_...}` placeholders resolved to fixture stubs via
    `substitutePackages`' `overrides`. The shipped package keeps its real
    dependencies, and offers no runtime override, so a host environment
    cannot redirect it.

  `touch $out` happens only after the harness exits 0, so a failing
  assertion fails the check. Tests are opt-in and never mocked: a harness
  exercises the real assembled code. The current harnesses
  (`scripts/agent/agent-plan-classify/test.sh`,
  `scripts/agent/agent-plan-create/test.sh`,
  `scripts/agent/agent-slot-cleanup/test.sh`,
  `scripts/agent/agent-command-run/test.sh` and
  `scripts/app-creator/app-creator-add-postgres-config/test.sh`, plus
  `scripts/agent/agent-migrate-persona-state/test.sh`) build
  temporary fixture trees with `mktemp -d`, and none of them calls Nix, Git,
  `agent-validate`, or a project formatter/linter: the classify harness only
  calls the classification/emission functions, the plan-create and
  slot-cleanup harnesses run the built script against a fixture agents dir
  and a fixture plan dir, the command-run harness runs the built runner
  against fixture command scripts in a fixture handoff directory and publishes
  into a fixture inbox, the migrate-persona-state harness runs the built script
  against a fixture state tree with a fixture `nono` stub, and the app-creator
  harness runs the built script
  against a fixture values file below a throwaway
  `PERSONAL_MONOREPO_LOCATION`. Nothing a harness does touches live state: the
  agents dir is redirected with `PI_CODING_AGENT_DIR`, the plan dir with the
  `AGENT_PLAN_DIR` override both scripts honor, the command-run harness
  redirects the handoff directory with `AGENT_COMMAND_DIR` and the message
  inbox with `AGENT_MESSAGE_INBOX_DIR`, and the migrate-persona-state harness
  redirects the pi state tree with `PI_STACK_PI_HOME` and the nono state dir
  with `PI_STACK_NONO_STATE_ROOT`, so the LIVE
  `/tmp/pi-agent-plans` (0600, owned by whoever dispatched) is never read,
  written, displaced or removed by a build, and neither are the live
  `/tmp/pi-agent-commands` or `/tmp/pi-agent-messages`. Every harness therefore
  stays runnable by a build user in a sandbox that has no access to another
  user's files.
  Native Go `_test.go` discovery is **not** implemented, so no
  `<name>-test` check is derived from one: a Go leaf's own `_test.go` files run
  inside `checks.<name>` itself (the Go package build runs `go test ./...`),
  and anything beyond them has to be a `test.sh` harness too.
- **Check dependency graph**: `leaves.<name>` never references a test;
  `checks.<name>-test` may reference `leaves.<name>`; and
  `checks.<system>.agent-validate` references all of them except the
  harnesses in `aggregateExcludedChecks`. Tests are never
  packages, so `packages.all`/`default`, group bundles, `devShells`, and
  `overlays.default` never include them, and the graph stays acyclic.
- **`checks.<system>.agent-validate` aggregate**: the flake exposes
  exactly one aggregate check — a `runCommand` marker with
  `buildInputs = <every check above except aggregateExcludedChecks>` — so
  `nix build .#checks.<system>.agent-validate` builds every leaf package,
  every `lib.sh`/`source.sh` shellcheck, and every optional `test.sh`
  harness except the excluded ones. It shadows the leaf `agent-validate`
  *package* in `checks` only: that package still lives in `baseChecks` and
  is built as a dependency of the aggregate, so there is no
  self-reference. This is the contract `agent-validate` preflights with
  `nix eval` and then builds with
  `nix build ./<flake>#checks.<system>.agent-validate` for any change
  inside `nix/scripts/`; see "Agent dispatch scripts" below.
- **Exported-assembler checks**: `tests/assemble-script.nix` returns one case
  per behaviour of `lib.assembleScript`, and `mkScripts` turns each into
  `checks.<system>.assemble-script-<case>` (`assembleScriptChecks`), which is
  part of `baseChecks` and therefore of the `agent-validate` aggregate. A case
  is either `{ actual; expect; }` (exact assembled-text comparison) or
  `{ actual; expectThrow = true; }`; both are evaluated at eval time by
  `mkAssembleScriptCheck`, through `builtins.tryEval` and `lib.assertMsg`
  inside an otherwise empty `runCommand`, so a wrong assembly fails the build
  with the expected and actual text printed and the check itself does no
  work, needs no network and no fixture tree outside the flake. The cases are
  evaluated through `self.lib.assembleScript` — the flake output, not the let
  binding — which is what makes them cover "usable from another flake" too.
  The custom library directories they read live in `tests/fixtures/`;
  `tests/fixtures/files-only/` (only a README, so no libs at all) and
  `tests/fixtures/no-lib-sh/` (a subdirectory with no `lib.sh`) cover
  discovery, `tests/fixtures/colliding-libs/` covers the built-in name
  collision, `tests/fixtures/cycle-libs/` the cycle, and
  `tests/fixtures/rewrite-libs/` the `./` rewrite (one lib with an extra
  file, one without).
- **`aggregateExcludedChecks`**: the list in `flake.nix` of check names the
  aggregate skips, for harnesses too slow or too operational to gate a
  change. `backup-stack-tests-test` is the only entry today, because it
  waits on backup-stack timeouts. Excluding a harness changes only the
  aggregate's inputs: the harness stays a `checks.<system>.<name>` output
  and builds only when a user or another agent asks for it by name.
- `x86_64-darwin` is excluded from `eachSystem`; scripts are expected to
  work on both Linux and macOS (the other darwin/linux systems).
- **Runtime dependencies** (`${PKG_<name>}` / `${EXE_<name>}`): a `run.sh`
  or `lib.sh` can declare a package it needs inline, as a placeholder that
  is itself valid bash (so the raw file still passes `shfmt`/`shellcheck`
  unchanged). Despite `PKG_`/`EXE_` being all-uppercase, shellcheck does
  **not** treat them as assumed-environment variables and will flag every
  use with `SC2154` (shellcheck's "assumed environment" exemption only
  covers names it recognizes as conventionally-external, not just any
  all-caps identifier) — so every file that uses a placeholder **must**
  declare it once, before first use, with the `:=` idiom below. The `:=`
  form is not matched by the substitution regex (which requires the `}`
  to directly follow the name), so the declaration line itself is left
  verbatim by `substitutePackages` and, at runtime, harmlessly assigns an
  empty value to a variable that's never read (the real value, substituted
  separately, is what `readonly`/subsequent uses see). **Never** use `:?`
  in its place — unlike `:=`, `:?` aborts the script if the variable is
  unset, which (before substitution rewrites the line) it always is in the
  raw source, so the built script would abort on every run. e.g.:

  ```sh
  jq -r '.foo' <<<"$input" # or:
  : "${EXE_jq:=}" # runtime-dependency placeholder, substituted at build time
  "${EXE_jq}" -r '.foo' <<<"$input"
  : "${PKG_jq:=}" # runtime-dependency placeholder, substituted at build time
  some-tool --data-dir "${PKG_jq}/share/doc"
  ```

  - `${PKG_<name>}` expands to the package's root store path (like
    `"${pkgs.<name>}"` in Nix); `${EXE_<name>}` expands to the package's
    main executable, via `lib.getExe` — but throwing a clear error
    instead of `lib.getExe`'s usual silent fallback if the package has no
    `meta.mainProgram` set.
  - **Name mapping**: bash identifiers can't contain `-` or `.`, so
    `<name>` is split on `__` into attribute-path segments (e.g.
    `PKG_python3Packages__requests` → `pkgs.python3Packages.requests`).
    Each segment is looked up under the current attrs first literally,
    then with `_` replaced by `-` (e.g. `PKG_nix_update` →
    `pkgs.nix-update`); if *both* the literal and dashed form exist it's
    an ambiguity error, and if *neither* exists flake evaluation throws
    `scripts/<script>: ${PKG_x} refers to unknown package '<attr
    path>'`, naming the script (errors are only attributed to the script,
    not a specific included lib, since substitution runs on the fully
    assembled text after `#include`s are already inlined).
  - **`PKG_`/`EXE_` are reserved prefixes**: any `${PKG_...}`/`${EXE_...}`
    occurring in a script, lib or `test.sh`'s text is always treated as a
    package reference, so a real environment variable with one of those
    prefixes cannot be used in a script/lib that also uses this feature — and
    neither can the pattern be written out as an example, comments included
    (see the first entry under "Gotchas").
  - Substitution happens **at Nix eval time** on the fully assembled
    script text (`substitutePackages` in `flake.nix`, run on
    `assembleScript`'s output — `assembleScript` itself is unchanged and
    stays pure text), via `builtins.split` + `lib.concatStrings`, which
    preserves Nix string context — i.e. a `${PKG_jq}`/`${EXE_jq}`
    reference forces `jq` into the build's runtime closure exactly as
    `"${pkgs.jq}"` would anywhere else in Nix. This is why it's
    `builtins.split`/`lib.concatStrings`, never
    `builtins.unsafeDiscardStringContext`, and never a build-time
    `sed`/`runCommand` substitution. `substitutePackages` also returns the
    de-duplicated list of every package referenced, which `mkShell` feeds
    into `writeShellApplication`'s `runtimeInputs` — so a bare, unquoted
    call to the tool (e.g. plain `jq` on its own, relying on `PATH`) also
    works, not just the `${PKG_...}`/`${EXE_...}` form. A script that uses
    no placeholders is byte-for-byte unaffected: empty `runtimeInputs`,
    identical text.
  - Because substitution runs on the already-assembled text, an included
    `lib.sh`'s placeholders are automatically carried through (and
    substituted) in every script that (transitively) includes it — the
    *value* never needs declaring more than once. But the `:=` shellcheck
    declaration above is a per-file requirement, not a per-value one: a
    lib must declare any placeholder it uses itself, even if a script
    that includes it (or another included lib) already declares the same
    one, because `libChecks` shellchecks each `lib.sh` on its own, in
    isolation, before any `#include` assembly happens (see below). If two
    included files (or a script and an included lib) both declare the
    same placeholder, the duplicate `:=` lines are harmless — each just
    re-assigns the same empty default to an already-declared variable.
  - `substitutePackages` is kept as one small, self-contained function
    (`{ pkgs, name, text }: { text; packages }`) independent of
    `assembleScript`, so it can be exported from the flake outputs for
    reuse by other flakes in a later change.
  - **Not supported in `source.sh`**: `source.sh` files are concatenated
    verbatim into `interactiveShellInit` (see the "`source.sh` rules"
    section above) and never passed through `substitutePackages`, so
    `${PKG_...}`/`${EXE_...}` placeholders there are left as literal text
    (and will fail at shell-eval time as unset-variable references, same
    as any other undeclared variable).
  - `libChecks`/`sourceChecks` (the `shellcheck` checks run against the
    raw `lib.sh`/`source.sh` files, before substitution) run shellcheck
    against each file **on its own**, not the assembled, `#include`d-in
    text — so a lib using `${PKG_x}`/`${EXE_x}` must carry its own `:=`
    declaration (see above) for `libChecks` to pass cleanly; verify this
    by running e.g. `shellcheck scripts/libs/<lib>/lib.sh` directly on a
    lib using the placeholder syntax and confirming no `SC2154`.
  - Previously documented as a known shortcoming ("`writeShellApplication`
    does not declare runtime dependencies") — see the gotcha below, which
    now documents this feature instead.

## Making changes

### Adding a script, lib, or source function

Use the scaffolders (all require `PERSONAL_MONOREPO_LOCATION` to be set,
and all refuse a name that already exists anywhere under `scripts/` —
as a top-level entry, as a member of any group, or as a group name
itself):

```sh
nix run .#scripts-create-script -- --script-name my-script
nix run .#scripts-create-lib -- --lib-name my-lib
nix run .#scripts-create-source-function -- --source-function-name my-function
```

All three also take an optional `--group <name>`, which creates
`scripts/<group>/<name>` instead of a top-level `scripts/<name>`
(creating the group directory if it doesn't exist yet) and validates
`<group>` as lowercase-kebab-case:

```sh
nix run .#scripts-create-script -- --script-name my-script --group my-group
```

Only use `--group` when the new name actually starts with that group's
prefix (see the placement convention in "Directory layout" above) — a
lib that doesn't match any group's prefix belongs in `scripts/libs/`
instead, which today means running `scripts-create-lib` *without*
`--group` and then `git mv`-ing the result into `scripts/libs/`
yourself (there's no `--libs`-shortcut flag).

Each copies its template — see
[`scripts/scripts/scripts-create-script/run.sh.tmpl`](scripts/scripts/scripts-create-script/run.sh.tmpl),
[`scripts/scripts/scripts-create-lib/lib.sh.tmpl`](scripts/scripts/scripts-create-lib/lib.sh.tmpl),
[`scripts/scripts/scripts-create-source-function/source.sh.tmpl`](scripts/scripts/scripts-create-source-function/source.sh.tmpl)
— into the new directory, substituting the given name. Names are
validated as lowercase-kebab-case, optionally with a single leading
underscore for internal-only scripts (see "Naming conventions" below).

The canonical `run.sh` skeleton (what `scripts-create-script` scaffolds)
includes `#include printing-and-output` and `#include args-and-help`, and
starts with `args_description`/`args_example`/`args_parse`; add
`#include env-checks` and `require_env`/`require_monorepo` calls if the
script needs environment variables. There is currently no scaffolder for
Go scripts (see "Go scripts" below).

### Adding a test for a script, lib, or source function

Drop a `test.sh` next to the leaf's classified file — there is no
scaffolder, and nothing else needs declaring anywhere. The builder
assembles it exactly like a `run.sh`, so `#include <lib>` works, and
`${PKG_...}`/`${EXE_...}` placeholders are substituted the same way. It
is then run once, in a writable sandbox directory with no network, with
`SCRIPT_SOURCE_DIR` set to the leaf's source store path, `SCRIPT_PACKAGE`
set to the built package (`run.sh`/Go leaves) or to the empty string
(`lib.sh`/`source.sh` leaves), and `SCRIPT_UNDER_TEST` set to the build the
harness should run — normally that same package. A leaf whose harness must
control the external processes its script executes gets a build-time stub
variant there instead, declared next to `mkTest` in `flake.nix`
(`startAgentHarnessStubs` for `start-agent`); the shipped package never
offers a runtime override for those.

Keep a harness readable and self-contained: small local assertion helpers
that count failures instead of aborting, `mktemp -d` fixture trees rather
than committed fixtures, no calls to Nix, Git, `agent-validate`, or any
project formatter/linter, and a non-zero exit on failure (the check only
`touch`es its `$out` after a successful run). The check is named
`<leaf-name>-test` and runs as part of
`nix build .#checks.<system>.agent-validate` unless its name is listed in
`aggregateExcludedChecks` (see the aggregate bullet above). See
[`scripts/agent/agent-plan-classify/test.sh`](scripts/agent/agent-plan-classify/test.sh)
and
[`scripts/agent/agent-plan-create/test.sh`](scripts/agent/agent-plan-create/test.sh)
and
[`scripts/agent/agent-slot-cleanup/test.sh`](scripts/agent/agent-slot-cleanup/test.sh)
and
[`scripts/agent/agent-command-run/test.sh`](scripts/agent/agent-command-run/test.sh)
for the examples so far.

A **newly added** harness is not covered by the check that a dispatch runs on
itself. Nix copies a local flake path out of a Git worktree by its tracked
files only, so an untracked `test.sh` never reaches `builtins.readDir` and
`hasTest` stays false for that leaf: the check that runs in the dispatch's
worktree validates the leaf's `run.sh` and skips the harness it just added.
(The harness is in the dispatch's `agent-validate` artifact `paths` -- that
discovery is Git-based and does include untracked files -- but nothing builds
it.) It is covered from the next run after it is staged, or immediately with
`nix build .#checks.<system>.<name>-test`.

The same tracked-files rule covers everything under `tests/`: those cases and
their fixtures are read at evaluation time, so a new file there only exists
for a flake build once it is staged (`git add -- nix/scripts/tests`). Unlike
the `test.sh` case above this one fails loudly instead of being skipped — the
`builtins.readDir` / `builtins.readFile` of an untracked fixture directory
throws while the flake is evaluated.

### Naming conventions

Scripts are grouped by a shared prefix (e.g. `context-*`, `vault-*`)
chosen as the first/simplest concept a user would reach for, so
tab-completion on that prefix reliably recalls the exact script name. A
leading underscore (`_name`) marks a script as internal-only — a helper
meant to be used by other scripts/libs, not invoked directly by a user.
The shared prefix is also, by convention, the name of the `scripts/`
group directory the script lives in (see the placement convention under
"Directory layout") — but the group is just a directory grouping for
flake outputs, independent of the `#include`/naming-prefix convention
itself.

### `source.sh` rules

- Function name must match the directory name exactly.
- Use `return`, never `exit` — these run in the user's interactive shell.
- No `set -e` / `set -u` / `set -o pipefail` — they'd leak into the
  caller's shell.
- Declare variables `local`.
- No `#include` support: the file is concatenated verbatim into
  `interactiveShellInit`, so it cannot call lib functions.
- No `${PKG_<name>}`/`${EXE_<name>}` runtime-dependency placeholder
  support either, for the same reason (see "Runtime dependencies" above)
  — those placeholders are only substituted in the text that
  `assembleScript` produces for a `run.sh` package build.

### Lib rules

- Functions only — never call `exit` (or anything with side effects) at
  top level, since the file is inlined into every consumer.
- Mark every function `#shellcheck disable=SC2329` (shellcheck can't see
  that it's called from the `run.sh` it gets concatenated into).
- A lib may `#include` other libs — includes are transitive, so a
  script that includes a lib automatically gets everything that lib
  (transitively) includes; it does not need to redeclare them itself.
- A lib may use `${PKG_<name>}`/`${EXE_<name>}` runtime-dependency
  placeholders the same as a `run.sh` (see "Runtime dependencies"
  above); the substituted *value* carries through automatically to every
  script that (transitively) includes the lib, since substitution runs
  on the fully assembled text. The lib itself must still declare each
  placeholder it uses with the `:=` idiom, even if a script that includes
  it declares the same one, required for `libChecks`, which
  shellchecks the lib file on its own (see "Runtime dependencies").
- Changing a lib affects every script that includes it (directly or
  transitively); check for callers before changing its behavior or
  signature.

### Go scripts

No scaffolder yet — set up manually: `go.mod`, `main.go`, and (if there
are external dependencies, i.e. a `go.sum`) a `vendor-hash.nix` file
exporting the `vendorHash` string. `version = "0.1.0"` in `flake.nix` is
a hardcoded placeholder with no cocogitto/release meaning. If there's no
`go.sum` (stdlib-only), `vendorHash` is `null` and no `vendor-hash.nix`
is needed. When deps change, update the hash with `nix-update
<name>`, or by setting `vendorHash` in `vendor-hash.nix` to
`lib.fakeHash`, running a build, and copying the `got:` hash it reports.

### Formatting / linting

- Shell: `shfmt -i 2` (2-space indent), `shellcheck`.
- Go: `gofmt`, `go vet`.
- Useful commands while iterating (none mandatory, pick what fits):
  `nix build .#<name>`, `nix run .#<name>`, `nix flake check`,
  `nix develop`, or rebuilding a consuming system. `agent-validate` is
  specific to the agent dispatch workflow, not a general-purpose check.

### Agent dispatch scripts

The `scripts/agent/` group implements the dispatch workflow that plans a
change (`agent-plan-create`), implements it in an isolated worktree
(`IMPLEMENT-<n>`), validates it (`agent-validate`), stages the result
(`agent-stage`), and can free a leaked dispatch slot by hand
(`agent-slot-cleanup`). Only the pieces that matter when changing these
scripts:

- **`agent-validate` selection.** With no arguments it discovers the files
  to validate itself, through `agent-git-discovery`: tracked changes against
  `HEAD` (staged and unstaged) plus untracked, non-ignored files, excluding
  `.agent/`. Any explicit `--path` values override that discovery
  completely, and a directory `--path` is re-expanded recursively at run
  time. Zero changed files with no `--path` is a successful no-op: no phases
  run, but a schema-3 artifact is still written with empty `paths`/`results`,
  and the failure count is reset. Real Git failures are errors, never an
  empty selection. Keep every filename in an array: Git-discovered paths
  may contain spaces, tabs, or newlines, so nothing may join them into a
  string and re-split it (`classify_paths` takes the repo root plus the
  actual path arguments).
- **Flake-owned paths and the aggregate contract.** `agent-plan-classify`
  records `AFFECTED_FLAKE_DIRS` (the nearest enclosing `flake.nix` root of
  every selected path, independent of file extension, including explicit
  directory overrides). Any path at or below one of those roots is
  "flake-owned": its legacy `LINT`/`BUILD_TEST` checks (shellcheck,
  `bash -n`, go vet/build/test, yamllint, statix, luacheck,
  `terraform validate`, hadolint, helm lint, `terragrunt hcl fmt`) are suppressed, because the
  flake's own `checks.<system>.agent-validate` aggregate covers them. `FORMAT`
  checks are never suppressed. `required_tools_for_profiles` mirrors that
  split: formatters are required for flake-owned files too,
  `nix` is required for every affected flake, and legacy lint/build tools
  only when a non-flake path will actually reach them. `*.lua` is its own
  profile: `stylua` is its `FORMAT` tool and `luacheck` its legacy `LINT` tool
  (one invocation per file, labelled with the file it covers). This repo's
  only Lua file is flake-owned, so its `luacheck` coverage comes from the
  mono-flake's `lua-config` check instead — see that flake's IMPLEMENTERS.md.
- **Markdown is recognized as check-free documentation.** `*.md` and
  `*.markdown` classify into `DOCS_FILES` instead of `UNKNOWN_PATHS`, and
  `agent-plan-create` reports them as `docs paths (no checks apply): <list>`
  rather than warning `No checks generated for: ...`. Docs get no checks by
  design — the per-script `README.md` convention documented in this file makes
  documentation a normal part of a change, so treating it as an unrecognized
  file type made every docs-touching plan allocation noisy. Nothing else about
  the docs profile is special: `record_flake_ownership` runs for every file
  before the extension `case`, so a changed `README.md` still makes its flake
  affected and its aggregate still covers it. Truly unrecognized files (e.g.
  `README.txt`) still land in `UNKNOWN_PATHS` and keep the warning, and the
  "no recognized file types" warning for a `--paths` list that emits no checks
  is unchanged. Directory overrides are unaffected: `classify_dir`'s `find`
  visits only the check-bearing extensions, so Markdown below a directory is
  neither classified as docs nor reported as unknown.
- **JavaScript has no check of its own, only an owner.** `.js`, `.mjs` and
  `.cjs` files classify into `FLAKE_OWNED_ASSETS` when a flake root owns them,
  and `agent-plan-create` reports them as `flake-owned JavaScript (covered by
  the enclosing flake's agent-validate aggregate): <list>`. There is no
  JavaScript profile: nothing in this repo lints or tests JavaScript on its
  own (there is no node toolchain in `required_tools_for_profiles`), so
  claiming a `node --test` or eslint check would name a check that never runs.
  What covers this repo's JavaScript — the `*.test.mjs` suites under
  `nix/agentic-ai-stack` — is that flake's `checks.<system>.agent-validate`
  aggregate, which is selected because `record_flake_ownership` runs for every
  file before the extension `case`: a JavaScript-only change therefore still
  requires `nix` and still builds the owning flake's aggregate. Outside a flake
  there is neither an aggregate nor a check, so such a file stays in
  `UNKNOWN_PATHS` and keeps its warning. Directory overrides behave as for
  Markdown: `classify_dir`'s `find` visits only the check-bearing extensions,
  so JavaScript below a directory is neither classified as a flake-owned asset
  nor reported as unknown (the flake roots under the directory are still
  discovered by the separate `flake.nix` search).
- **Terraform-or-OpenTofu.** `.tf` directories are formatted and validated
  by whichever of `terraform` or OpenTofu's `tofu` is on `PATH`:
  `tf_binary` prefers `terraform` and falls back to `tofu` (printing
  `terraform` when neither exists, so a preflight failure names the familiar
  binary). `required_tools_for_profiles` requires the resolved binary, and
  the `terraform fmt`/`terraform validate` checks invoke it -- the check
  labels keep naming terraform because they name the check, not the binary.
- **Terragrunt HCL.** `*.hcl` is its own profile (`HCL_FILES`), gated by one
  read-only `terragrunt hcl fmt --file <path> --check` `LINT` check per file
  (label `terragrunt hcl fmt(<path>)`), with `terragrunt` in
  `required_tools_for_profiles` whenever a non-flake `.hcl` file will actually
  reach it. Every `.hcl` file in this repo is a terragrunt config
  (`terragrunt/root.hcl`, `<cluster>/env.hcl`,
  `<cluster>/<module>/terragrunt.hcl`) and `terragrunt/` sits outside any
  flake, so the check always runs for a terragrunt change. Two constraints
  explain why the gate looks like this:
  - **`hcl fmt --check` is scoped per file, never whole-tree.** Without
    `--file` it walks the whole tree, and terragrunt reports *every* file
    containing a heredoc as unformatted regardless of layout — verified on
    `terragrunt/root.hcl` with five different layouts (`<<-EOF` with the body
    at 4, 2 and 0 columns, plain `<<EOF` at 0, and the heredoc moved into
    `locals`), while the same file without the heredoc passes. A whole-tree
    run can therefore never be green, and it would mask real drift in the one
    file a change actually touched.
  - **`terragrunt hcl validate` is deliberately not a gate.** It is an
    evaluation-time check, not a parse check: it runs `get_env`, `run_cmd`
    (keepass) and each `generate` block, i.e. real `nix build`s. Running it
    over `terragrunt/` reports no HCL parse errors at all — only
    environmental failures (missing `EMAIL_ADDR`/`VPN_AUTH`/`VAULT_ADDR`/
    `VAULT_TOKEN`, no keepass environment, one `nix/terraform` module
    evaluation failure) — so it cannot pass in a sandbox or CI. A parse error
    still surfaces: `hcl fmt` has to parse the file before it can format it.
- **Preflight, exit 24, and `--warn-missing-flake-checks`.** Before any
  formatting, `agent-validate` resolves the current system with
  `nix eval --raw --impure --expr builtins.currentSystem` and checks each
  affected flake for `checks.<system>.agent-validate` with `nix eval` (which
  instantiates the attribute without building it). All missing contracts are
  reported together and normally exit `24` before any check runs; an
  operational Nix evaluation failure is a check failure (10/21/22), never a
  missing attribute. With the manual `--warn-missing-flake-checks` flag the
  full gap list is printed, the available checks still run, the missing
  aggregates are skipped, and both the warning mode and the gaps are
  recorded in the artifact. Each existing aggregate is built with exactly
  `nix build <local-flake-dir>#checks.<system>.agent-validate` (an explicit
  `./` prefix for relative local paths, so Nix does not read the argument as
  an indirect flake ref); there is deliberately no generic
  `nix flake check` fallback, so a flake without the contract cannot be
  silently under-validated.
- **The artifact.** A passing run writes `.agent/validated.json` with
  `schema_version: 3` plus `validator`, `tree_sha` (the working tree
  excluding only `.agent/`), `timestamp`, `selection` (`git-discovery` or
  `explicit-paths`), `warn_missing_flake_checks`, `missing_flake_checks`
  (`[{"flake": ..., "check": ...}]`, empty normally), `paths` (the explicit
  overrides or the discovered files), `results`, and `tool_versions`.
  `agent-stage` only recomputes and compares `tree_sha`, so it stays
  compatible with new schema versions. A no-op run writes the same artifact
  with empty `paths`/`results`.
- **Permissions are per-dispatch and exact-match.** `agent-plan-create`
  grants a dispatch exactly plain `agent-validate` (no arguments) through an
  exact-match `permission.bash` allow rule on its own copy of
  `IMPLEMENT-<n>.md`, plus one such rule per `--allow-bash <cmd>` flag
  occurrence, merged after the validate rule in the order the flags were
  given (rules are last-match-wins, so a specific allow lands after the
  template's broader denies). Every rule is written as a single-line
  double-quoted mapping key, because mikefarah/yq would otherwise emit YAML's
  explicit-key form for a key longer than 128 chars, which the permission
  system cannot parse — it falls through to deny. There is deliberately no
  secondary mode or any other after-the-fact amendment path into the agents
  dir: grants are planning metadata, declared on the same invocation that
  writes the plan, and `run_frontmatter` is an internal helper of the primary
  flow whose target is always the definition that run allocated. Discovery of
  the changed files happens inside agent-validate at run time.
  `--paths`/`--new-paths` remain required/
  optional planning metadata: they are resolved relative to the caller's cwd
  (a missing `--paths` entry is a hard error), drive the required-tool
  preflight and the tool classification, and are recorded in the generated
  plan as repo-relative lists. They are never turned into `agent-validate`
  arguments and never appear in the allow rules, so the plan file's
  `## Planning paths` section is descriptive, not executable.
- **The dispatch model is chosen on the same call.** `IMPLEMENT.md` carries
  `locked: true`, and pi ignores a dispatch-time model override for a locked
  agent, so `subagent`'s own `model` parameter cannot change what an
  `IMPLEMENT-<n>` dispatch runs on. `agent-plan-create --model <id>` is the
  supported way to pick one: it validates `<id>` against an explicit
  allow-list (`ollama-cloud/deepseek-v4.1-flash`, `bbd-local/qwen3.5-35b-a3b`,
  `ollama-cloud/glm-5.3-flash`) before any slot is allocated, then rewrites
  only `.model` in the per-dispatch
  definition via `yq` (with the value passed through `strenv`, never into the
  expression text), so `locked: true` and the template's permission rules are
  kept and the base template itself is never touched. A rejected or missing
  value exits non-zero with no definition and no plan file written; a failed
  frontmatter rewrite releases the slot instead of leaking it. Omitting the
  flag changes nothing, so the default dispatch keeps the template's model
  exactly as before. `ollama-cloud/glm-5.3-flash` is the same failover model
  the work persona's router falls back to, so a dispatch can be pinned to what
  the planning session itself runs on when the primary is out of window. A
  model added here must exist in the provider config
  first -- an id the provider does not serve fails at dispatch, not at flag
  validation.
- **`agent-slot-cleanup`** frees one dispatch slot at the file level,
  removing exactly the two files `agent-plan-create` allocates for it:
  `${PI_CODING_AGENT_DIR:-/var/lib/pi/.pi/agent}/agents/IMPLEMENT-<n>.md` (the
  per-dispatch definition carrying that dispatch's permission rules) and
  `${AGENT_PLAN_DIR:-/tmp/pi-agent-plans}/IMPLEMENT-<n>.md` (the dispatch's
  plan file; the default is the live shared path, and the `AGENT_PLAN_DIR`
  override exists only so a test harness can point both this script and
  `agent-plan-create` at a throwaway directory). The agents-dir default is
  the deployment's persistent tree (`FIXED_AGENT_DIR` in
  `nix/agentic-ai-stack`'s `scripts/lib-common.sh`), not `$HOME/.pi/agent`:
  it lives under the pi sandbox user's home and is where the live dispatch
  definitions actually are, so a `$HOME`-based fallback aimed the cleanup at
  a tree nobody used. `agent-plan-create` and `agent-stage` resolve the same
  default, so plan-create, stage and cleanup always operate on one tree;
  `PI_CODING_AGENT_DIR` still overrides it in all three (the harnesses rely
  on exactly that). It is the same pair `agent-stage --slot <n>` removes as a
  side effect of a successful stage, exposed on its own for the cases where
  that side effect never ran: an interrupted pre-dispatch (slot allocated,
  dispatch never started), or a stage step that errored before its cleanup,
  leaving a definition and plan file behind for work that already finished.
  `--slot <n>` is required and must be an integer in `1..10`, the `MAX_SLOTS` slot
  pool `agent-plan-create` allocates from (each script declares its own copy
  of that literal; keep them, and
  `nix/agentic-ai-stack/personas/work/agent/subagents-worktrees.json`'s
  `worktreeAgents` list, in sync). Each of the two paths is reported as
  `removed:` or `absent:`, and both being absent is a successful no-op (`slot
  N already free`, exit 0) with `rm -f` semantics throughout, so purging an
  already-clean or half-clean slot never errors. It is purely file hygiene:
  no git (no branches, worktrees, index or working tree changes) and no
  worktree-extension state -- a leftover `pi-agent-*` branch belongs to
  `agent-clean-branches` -- and `IMPLEMENT.md` plus every other slot's files
  are never touched. Safe only when no agent is actively working in that
  slot: while one is, its worktree and branch are still live and `agent-stage
  --slot <n>` owns the cleanup, so let it finish instead of destroying the
  running dispatch's permission rules and plan underneath it.
- **`agent-slot-cleanup` escalates through sudo, once, per file.** The live
  agents tree is owned by the pi sandbox user, while the sanctioned runners
  (`agent-command-run`, the user's own shell) execute as the host user, so an
  unprivileged `rm -f` of a live definition fails with `EACCES` -- that is
  why freeing a leaked slot by hand used to need a manual `sudo rm`.
  `remove_file_or_escalate` makes the script do it: it attempts the removal
  unprivileged, and only if that fails does it name the path, its actual
  owner and the fact that the tree belongs to the pi sandbox user, then
  re-exec itself once via `sudo -- env PI_CODING_AGENT_DIR=...
  AGENT_PLAN_DIR=... <script> --slot <n>` (both overrides always exported, so
  the elevated run resolves the same two paths; `--slot` alone so it does a
  clean fresh parse). Guards: exactly one escalation attempt, never a retry
  loop -- the root-run branch of the function reports and exits 1 instead of
  re-execing, so sudo cannot be entered twice; `sudo` missing from `PATH`
  prints the exact `sudo rm -f` command to run by hand and exits 1; a file
  the first pass already removed simply reports as `absent:` in the elevated
  run, so the re-exec is idempotent; and a caller that CAN remove the file
  never involves sudo at all. Interactive sudo prompts are fine here because
  the sanctioned runner has a tty. The harness exercises the no-sudo branch
  only -- a non-writable fixture agents dir stands in for the ownership
  boundary -- so a build sandbox never prompts or elevates.
- **`agent-format`** owns the `FORMAT` phase (`agent_format_emit_phase`);
  `agent-plan-classify` owns classification, flake ownership, tool
  requirements, and the legacy `LINT`/`BUILD_TEST` emitters plus
  `emit_flake_build_phase`. Neither lib calls `exit`; the caller decides what
  a failure means.

### Host command handoff (`agent-command-suggest` / `agent-command-run`)

The other half of the agent group: a way for the sandboxed agent to get a
command run OUTSIDE its sandbox (ssh to a homelab host, a host rebuild, a
local git command it is denied) instead of printing it for the user to
copy-paste, with the output left in a file the agent can read back.

- **Trust model: the agent SUGGESTS, the human REVIEWS and EXECUTES.**
  `agent-command-suggest --description <text> --body <text>` only writes a
  command script -- it never runs what it is given. `agent-command-run <NNN>
  [--yes]` is the human side: it prints the whole script under a REVIEW header
  with its description, asks for confirmation (only an explicit `--yes` skips
  the prompt, never the review), then runs it. Declining prints `declined;
  nothing was run` and exits 0; with no interactive terminal the runner
  refuses rather than assuming yes.
- **Directory and modes.** Everything lives in `/tmp/pi-agent-commands`, which
  is deliberately outside the repository: `/tmp` is the one place both the
  sandboxed agent (uid pi) and the user can reach, the same reason
  `/tmp/pi-agent-plans` holds dispatch plans. The directory is created on
  demand by `agent-command-suggest` with mode `1777` (sticky and
  world-writable, like `/tmp` itself) because the user's runner has to create
  the result file inside it; an existing directory with a different mode is
  corrected with a warning, never silently used.
- **Files.** `agent-command-suggest` takes the lowest free number `001`..`999`
  and writes `<NNN>-<slug>.sh` (slug derived from the description: lowercased,
  non-alphanumerics collapsed to `-`, at most 40 chars) with mode `0755`, a
  generated header (a single `# DESCRIPTION: <text>` line, the suggestion
  date, and the fact the pi-sandbox agent suggested it), `set -euo pipefail`,
  and the `--body` text verbatim. It prints the path, then the description,
  then the `agent-command-run <NNN>` instruction. The runner also accepts no
  argument at all: it then picks the highest-numbered script in the directory
  and names it in a status line before the review banner, which is the common
  case when only one suggestion is outstanding.
- **Results.** `agent-command-run` tees `bash -x <file>` (stdout and stderr,
  with the trace) into `<NNN>-<slug>.out` under `umask 022`, so the result is
  mode `0644` and readable by the agent, and appends a final
  `EXIT STATUS: <code> (wall time: <n>s)` line. It never edits the command
  script, always runs it with `bash`, and exits with the command's own status.
- **Completion messages are the producer side of the Pi message inbox.** Once
  the result file is complete, the runner publishes exactly ONE message into
  `/tmp/pi-agent-messages`, the directory the Pi extension owns and watches:
  every non-hidden regular file there is one message, its file name is the
  message header and its UTF-8 contents are the body. The header is
  `command-complete-<stem>-exit-<status>-<timestamp>`, where `<stem>` is the
  result file's name without `.out` and with everything unusable in a shared
  file name collapsed to `-`, and `<timestamp>` is the UTC completion time to
  the second in `YYYY-MM-DDTHH-MM-SSZ` form (RFC3339 with `:` replaced by `-`,
  so the header is a portable file name). The timestamp is what makes a rerun of the same
  suggestion with the same exit status publish a fresh name instead of the name
  of a message a reader has already handled. An occupied name still gains an
  increasing numeric suffix (`.1`, `.2`, ...), so a publication in the same
  second adds a message instead of replacing one. The body says the command
  completed, repeats its exit status and wall time, and gives the exact result
  file path to read. Publication is announced on the status lines.
- **A message is never visible half-written, and never replaces another.** The
  body is written in full to a hidden `/.message.XXXXXXXXXX` temporary file
  inside the inbox itself, chmod'ed `0644` (readable by the pi user whatever
  group it is in), then renamed into place with `mv -n` -- so a watcher only
  ever sees non-hidden complete messages, and an existing message is never
  overwritten. Every failure past the temporary file's creation removes it, so
  a broken notification cannot leave an orphan in a watched directory.
- **Notification is best-effort and never changes the outcome.** The extension
  creates the inbox; this runner never does. A missing inbox, an unwritable
  one, a write error or an exhausted suffix space prints a warning naming the
  inbox, followed by the manual fallback (read the result file directly), and
  the command's own exit status, review output and confirmation behaviour stay
  exactly as they were. Nothing is published when the command does not run:
  declining and every pre-execution failure exit ahead of the publication step.
  Producers are trusted pi-group members; multiple sessions and missed
  filesystem watch events are accepted limitations of the protocol, which is
  why a published file is the whole message and its body is what to act on.
- **Test-only directory overrides.** `AGENT_COMMAND_DIR` and
  `AGENT_MESSAGE_INBOX_DIR` replace the two live `/tmp` directories, exactly as
  `AGENT_PLAN_DIR` does for the plan-create and slot-cleanup harnesses: they
  exist so `scripts/agent/agent-command-run/test.sh` can point both at a
  throwaway `mktemp -d` tree, which a build user can read and write and the
  live directories are not. Nothing else in the runner depends on them.
- Both are dependency-light leaf scripts in the `agent` group (bash +
  coreutils only, no `${PKG_...}`/`${EXE_...}` placeholders), and neither needs
  mono-flake wiring: `modules/roles/universal/personal-development.nix`
  already installs `inputs.scripts.packages.all` on both personal machines.

## Legacy work persona state migration

`agent-migrate-persona-state` is the ONE place the legacy work agent dir is
related to the persona hierarchy's naming, and it deliberately lives outside
`nix/agentic-ai-stack`: the stack names a persona's tree `agent-<persona>`
(`agent_dir_for` in `scripts/libs/agent-dirs`), `work` predates that and stays
at `agent/`, and the rename is a host-side once-only step rather than
launch-time logic. Nothing calls the script automatically, and the stack keeps
no migration code of its own.

- **It aliases, it never moves.** The only write is one symlink
  (`/var/lib/pi/.pi/agent-work -> agent`, relative so a relocated tree stays
  valid), created without `-f`, so a target that appears concurrently is never
  overwritten. A failed `ln -s` is re-classified rather than forced: the run
  then succeeds only when what appeared is already the alias itself (a link
  resolving to the legacy directory), and otherwise refuses naming it. No file
  inside either directory is read, so
  `auth.json` and any other credential material is untouched by construction;
  no owner, group or mode is ever changed.
- **The decision is one read-only classification** (`classify_state`), reported
  verbatim by `--dry-run`: `error` (refuse and name the fix), `noop` (fresh
  installation, or no legacy state), `ok` (already the correct alias,
  idempotent), `create`. The refusal set is the safety contract — a symlinked,
  non-directory or foreign-owned `PI_HOME` or legacy dir; a legacy dir whose
  real path is not `$PI_HOME/agent`; a standard name holding independent state
  (a real file or directory, never merged with the legacy data — which tree is
  authoritative is a human decision); a standard name that is a symlink
  resolving anywhere else or dangling; and a legacy dir that is absent while
  the standard name exists, so a fresh installation gets no link rather than a
  link to nothing.
- **The live-session check is whole-stack, asks for JSON, and only runs before
  a write.** It runs `nono ps --json` against the shared nono state dir
  (`nono_state_dir`, honoring the same `PI_STACK_NONO_STATE_ROOT` override the
  stack uses) and reads the answer with `jq` as a JSON array: an EMPTY array is
  the only answer that means "no session". A populated array is reported
  verbatim as a live session; malformed output, a non-array document, a second
  JSON value, a missing or unusable `nono` (`NONO_BIN` wins, and is never
  silently skipped for PATH when it is not executable), a failing
  `nono ps --json`, or a probe that cannot be run as the pi user are all "cannot
  establish" and refuse too. The array is what separates an idle stack from an
  unreadable answer: `nono` 0.82.0 prints
  `No running or detached sessions. Use --all to include exited sessions.` on an
  empty state and `[]` only under `--json`, so the text form carries no session
  data to count. `nono ps` does not report a persona, so every session blocks
  the migration. `--dry-run` skips the check instead of escalating, which is why
  its report is the file-level decision only. The check is a snapshot taken
  immediately before the link is created, not a lock, so not starting a new
  session in between stays the operator's responsibility; neither the help text
  nor the README may imply otherwise.
- **The probe always runs in the pi account's context, and readability from
  here decides nothing.** nono validates the *caller's* ownership of its session
  state, so a probe run as anyone else answers about that account's uid rather
  than about this stack's sessions — observed on a real host as `state is owned
  by uid 10001, expected 501`, with the identical probe succeeding as pi. The
  script therefore asks `id -un` which account it is and runs the probe in place
  only when that is `PI_USER`; every other caller, root included, gets it once
  through `sudo -u <pi user>`, which is the same least-privilege transition the
  write uses (and the reason the previous "in place whenever the state dir is
  readable" rule was wrong: a pi-owned store below a parent the host user cannot
  traverse looked *absent* rather than unreadable, and a readable one produced a
  foreign-uid answer). Root is no longer special-cased into a refusal: it simply
  needs no password. Three outcomes are kept apart rather than collapsed: the
  probe's own JSON (parsed as above), the one token the elevated program prints
  when the state dir does not exist (`NO_STATE_DIRECTORY`, the successful "no
  session has ever registered" no-op — decided inside the pi context, since a
  directory this caller cannot stat is indistinguishable from a missing one), and
  a failing status, which covers both a failing `nono` and a refused privilege
  transition. An identity that `id -un` cannot establish is itself "cannot
  establish" and refuses before the probe runs.
- **`jq` is a declared runtime dependency, not an ambient one.** The
  `:=` placeholder line sits in the live-session section, so `substitutePackages`
  puts the flake's `jq` into the script's `runtimeInputs` and the installed
  script carries an absolute jq path. No `PATH` fallback exists: a copy of the
  raw file would have no jq and the probe fails closed, which is the correct
  answer for a run that cannot read the session list.
- **One sudo escalation for the write, once, never in a loop.** The state tree
  belongs to the pi sandbox user while the sanctioned runner is the host user, so
  the unprivileged `ln -s` is attempted first and only its failure escalates,
  once, through `sudo -u <pi user>`; the root branch reports instead of re-execing
  (no second attempt is reachable), and a host without sudo on PATH gets the exact
  `sudo -u ... ln -s ...` command printed. Same shape as
  `agent-slot-cleanup`'s removal escalation, and the same transition the
  live-session probe takes (see above).
- **Test-only overrides**, in the style of `AGENT_PLAN_DIR`: `PI_STACK_PI_HOME`
  (the state tree), `PI_STACK_PI_USER` (the owner it must be attributed to),
  `PI_STACK_NONO_STATE_ROOT` and `NONO_BIN`. The harness
  (`scripts/agent/agent-migrate-persona-state/test.sh`) needs all four: a build
  user cannot create a directory owned by another user, so it points the
  ownership expectation at its own user while the ownership REFUSAL is still
  exercised (by expecting a user nothing is owned by). Its `nono` is a fixture
  stub: it accepts any flags (so the probe's `--json` is the script's business,
  and `--json` in its recorded arguments is asserted), answers with
  `FAKE_NONO_PS_JSON` (an empty array by default, and the malformed and
  non-array answers the probe must refuse), and can exit non-zero through
  `FAKE_NONO_PS_STATUS`; every fixture tree is writable by the build user, so
  the script's one write succeeds unprivileged and the sudo branch *for the
  link* is never entered.
- **The harness reaches both probe contexts through PATH, not through real
  privileges.** Because the probe is now decided by which account the script
  runs as, a fixture directory is prepended to the harness's `PATH` for each
  script invocation, holding two stubs: `id` (answers `-un` with
  `FAKE_ID_USER`, i.e. this user — "already pi" — by default, and fails under
  `FAKE_ID_STATUS`) and `sudo` (records what it was asked to run into
  `FAKE_SUDO_ARGV_FILE`, fails under `FAKE_SUDO_STATUS`, and otherwise drops the
  `-u <user>` pair and runs the rest in place). That is what makes the escalated
  context assertable hermetically: the harness checks that the transition was
  asked for `PI_USER` with `--json` intact, then the fixture `nono` proves the
  probe really executed. Covered this way: in-place probing (no sudo asked at
  all), a host-readable state dir whose probe still goes to pi (the regression),
  a live-session refusal reached *through* the transition, the root context,
  an identity that cannot be established (failing and empty `id`), a refused
  transition, an absent state dir answered from either context, and a state dir
  this caller cannot enter (mode `0000`) deciding nothing. The one branch left
  unexercised is a missing `sudo` on `PATH`: a stub is what makes the transition
  assertable at all, and removing it would fall through to whatever real `sudo`
  the build host happens to have, so it is guarded the same way as the write's
  long-standing no-sudo branch instead.
- The one-time pre-launch procedure itself is user-facing and lives in
  [README.md](README.md#one-time-legacy-work-persona-state).

## The pi sandbox launch wrapper (`start-agent`)

`scripts/start-agent` is the ONE host wrapper for launching the pi agent
sandbox. It is a THIN ALIAS: it delegates the whole launch to
`nix run $PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack#start-agent` and adds
nothing of its own. It replaced the separate `start-pi-agent` and
`start-dm-agent` wrappers, and it is deliberately NOT where a launch is
configured.

What lives here, and what does not:

- **Here:** the delegation itself. `PERSONAL_MONOREPO_LOCATION` is required
  (the stack app is run from it), so a missing or wrong value fails with a
  named error instead of a nix error; `--help` is answered locally and never
  needs a monorepo or nix (its full flag reference is the stack launcher's own
  `--help`); and every other argument is passed through after `--`, so `nix
  run` never parses one and the stack launcher receives the caller's argv
  exactly as given, order and spaces included. The launch works from any
  directory because the flake reference is absolute, and `${EXE_nix}` is a
  runtime-dependency placeholder, so `nix` itself is fixed at build time.
- **Not here (deliberately):** everything a persona's launch needs. Its launch
  settings (`launch.json`: default arguments, default workdir, secret
  retrieval) are read, validated and applied by `nix/agentic-ai-stack`'s own
  launcher (`scripts/libs/persona-launch`), which is what makes a wrapper
  launch and a direct `nix run .#start-agent` identical. `--profile`,
  `--workdir`, `--secret` and every other launch flag belong to that launcher:
  it owns their precedence, their validation and their documentation
  (`nix/agentic-ai-stack/personas/README.md`). Moving any of that back into
  this script would give one launch two configurations to obey; the
  `start-agent-test` harness pins that this one carries none (no launch
  settings path, no secret source, no argument parser, no
  executable-selecting environment variable).
- **Retired interface.** `--campaign PATH` is gone (use `--workdir`, which
  overrides DM's configured campaign default) and `LLAMA_API_KEY_FILE` is gone
  (the agenix path is a launch-settings argument, so a host with a nonstandard
  mount edits that persona's `launch.json`).
- **The harness** (`scripts/start-agent/test.sh`) runs a BUILD-TIME variant of
  the wrapper whose `${EXE_nix}` is a fixture stub (`flake.nix`'s
  `startAgentHarnessStubs` and `mkTest`'s `SCRIPT_UNDER_TEST`; the shipped
  package keeps the real `nix` and offers no runtime override, so a host
  environment cannot redirect it). It pins the delegated argv for no arguments,
  for a long flag list and from an unrelated working directory; that the
  launcher's exit status is the wrapper's; that a missing or incorrect
  `PERSONAL_MONOREPO_LOCATION` fails before any nix invocation; `--help`; and
  that the SHIPPED text carries no launch configuration of its own. Nothing
  touches live KeePass, real secrets, host state, the network, or a real flake
  evaluation.

## kommit's completion notification

`kommit` (`scripts/kommit`) is the other producer of that inbox protocol, so a
commit run from inside the sandbox tells the agent what happened instead of
leaving it to poll the repository. Only the pieces that matter when changing
it:

- **One message per actual invocation, on both outcomes.** `main` publishes
  after the run returns, so `--help` and every flag-parsing exit publish nothing
  (they leave through the flag parse in `main` ahead of that point), while a failed or
  aborted commit publishes a failure message. `--silent` is the only
  user-facing override and suppresses publication entirely.
- **The header names the exit status and the completion time.**
  `completionMessage` builds `kommit-complete-exit-<status>-<timestamp>`, where
  the timestamp is the run's completion time normalized to UTC and rendered
  second-resolution with `:` replaced by `-` (`2006-01-02T15-04-05Z`,
  `messageTimeLayout`), so the header is a portable file name. The time is part
  of the header because the inbox keeps the headers a session already handled: a
  run whose message was removed would otherwise republish under a name the
  reader has already seen. Two runs completing in the same second are the
  remaining collision, and the numeric suffix below resolves them.
- **The message reports what the run did, not what it meant to do.** `run`
  returns a `runOutcome` whose `committed` field is set only when `runCommit`
  returned nil, so "nothing to commit", an aborted edit and a commit a hook
  rejected all publish `Commit: not confirmed`. That line is deliberately not
  "no commit was made": `runSplit` commits package by package, so a failure in a
  later package leaves earlier commits in place. A commit followed by a failed
  push publishes success plus `Push: failed`, because `maybePush` only ever
  warns; its `pushOutcome` return value exists for this message alone.
- **Publication is atomic, never replaces a message, and never creates the
  inbox.** The body is written in full to a hidden `.message.*` file inside the
  inbox itself, chmod'ed `0644`, then `os.Link`ed onto a unique non-hidden name
  and the temporary name removed. A link, not a rename, because a rename would
  replace an existing message instead of stepping past it, and check-and-create
  stays one atomic step, so a reader never sees a partial message. An occupied
  header -- now only possible for two runs completing in the same second, or two
  runs of the same outcome with a pinned clock in a test -- gains an increasing
  numeric suffix (`.1`, `.2`, ...), bounded by `maxPublishAttempts`, and every
  failure past the temporary file's creation removes it. A missing or unwritable
  inbox is only ever a warning naming it, exactly as in `agent-command-run`:
  kommit never creates the inbox and never changes its mode.
- **Body content stays bounded and non-sensitive.** It states the outcome, the
  commit verdict, the push verdict and a failure summary built only from fixed
  labels: nothing git, a hook or a path printed is ever repeated, because a
  message is delivered to an unauthenticated inbox. `failure.go`'s
  `summarizeFailure` is the only route from the run's error to the body. It
  reports the failing stage from `gitStageLabels` (the git subcommands kommit
  itself runs; anything else degrades to `git`, and a non-git error to
  `kommit`), the numeric exit status when the failing command had one (`0`
  means unknown, and the status is then omitted), and the hook IDs that reported
  a failure. `gitCommandError` keeps the whole combined output and its `Error()`
  still prints it, so the terminal keeps the full detail together with the
  preserved commit message path `commitFailureError` appends.
- **Only two hook IDs can be named, and only from their own failure lines.** A
  commit a pre-commit hook rejected prints `- hook id: <id>`; `recognizedHooks`
  keeps just `detect-secrets` and `sync-pi-extensions` (`reportedHooks`, the two
  IDs `.pre-commit-config.yaml` defines), deduplicated and bounded by
  `maxReportedHooks`, and emits `Hooks: ...` only when it matched one. Nothing
  else in the output is read, so a hook name, a line that only resembles one, a
  control sequence or a secret value cannot reach a message, and a missing match
  is never read as success: the stage label and status still report the failure.
  A failed retry reports the retry's own error, because `commitWithMessage`
  wraps the retry's failure and `errors.As` finds the outermost
  `gitCommandError`.
- **The exit status is the run's own.** `exitCode` reads the `runOutcome` that
  `main` exits on, and `notify` cannot influence it. The inbox side labels every
  message unauthenticated, so a message is a hint to act on, never
  authorization.
- **The inbox directory and the completion time are parameters, not lookups.**
  `notify`/`publishMessage` take the inbox directory and `main` passes the
  `messageInboxDir` constant, while `notify` and `completionMessage` also take
  the completion time and `main` passes `time.Now()`; a test therefore points
  them at a `t.TempDir()` and a fixed instant without widening the public
  surface or depending on the clock. The tests are native Go tests in
  `notification_test.go` and `failure_test.go` (the message body and the safe
  failure summary), with `main_test.go` covering flag parsing through
  `newFlagSet` (the flag set `main` parses, bound to a `cliOptions` and a
  writer), which the Go
  package's own build runs (`go test ./...`) as part of
  `checks.<system>.kommit`; the `-test` harness mechanism below stays for a
  leaf's non-Go checks and is not involved here.

## Gotchas

- **A placeholder-shaped example is substituted wherever it appears, comments
  included.** `substitutePackages` regex-scans the fully assembled text of a
  script, lib or `test.sh` harness, so literal `${PKG_<name>}`/`${EXE_<name>}`
  written inside a comment (or a heredoc) is resolved as a real package
  reference and fails evaluation with `refers to unknown package '<name>'` —
  the reason `scripts/agent/agent-command-run/test.sh` once broke the whole
  flake. Describe the feature without the braces when writing prose about it
  ("declares no runtime dependencies"), never with an example that looks like
  a real reference.
- The `./` rewrite (see "How it works") only rewrites `./` where it
  starts a path token (after whitespace, a quote, `(`, or `=`) — but
  that's still a textual pattern match, not a real path parse, so
  review generated/templated `run.sh` files for a stray `./` right
  after one of those characters that wasn't meant to be a path.
- `#include` directives are resolved transitively (post-order,
  dependency-first) and each lib is emitted at most once per script, so
  redundant includes are harmless; see `assembleScript` in `flake.nix`
  for the exact algorithm and the cycle/missing-lib/duplicate-function
  errors it can throw.
- `nix run .#<group>` does not work — group bundles are `symlinkJoin`s,
  not apps; use `nix shell .#<group>` or `nix develop .#<group>`
  instead. `nix run .#<name>` still works for individual scripts.
- Helm charts that declare dependencies are `helm dependency build`-ed before
  they are linted, as a separate `LINT` check entry ahead of `helm lint`
  (`chart_needs_dependency_build`/`emit_lint_phase` in
  `agent-plan-classify/lib.sh`). The reason is dispatch isolation, not chart
  hygiene: an IMPLEMENT worktree is a detached checkout, so it never contains
  the gitignored `charts/*.tgz` subcharts that resolution writes, and linting
  such a tree fails on the first `include` of a subchart template (e.g. "no
  template common.mergeGroupOverrides associated with template gotpl") instead
  of on anything the dispatch changed. Build reads the tracked `Chart.lock`
  and writes only into the chart's own gitignored `charts/` directory; `helm
  dependency update` is never used, since it would rewrite `Chart.lock` and
  dirty the tree `agent-stage` compares its `tree_sha` against. A chart with
  no `Chart.lock` gets no dependency build (build refuses to run without one),
  as does one whose `dependencies:` is absent or an empty list.
- A `test.sh` on its own never makes a directory a leaf: a directory
  holding only `test.sh` still classifies as a group (and throws if it is
  nested). A harness only ever attaches to an already-recognized
  `run.sh`/Go/`lib.sh`/`source.sh` leaf, and removing that leaf file
  silently drops the harness with it.
- `writeShellApplication` only shellchecks at build time and declares no
  runtime dependencies on its own; a script that needs a package should
  declare it inline via `${PKG_<name>}`/`${EXE_<name>}` (see "Runtime
  dependencies" above) so it lands in `runtimeInputs` rather than relying
  on whatever happens to already be on `PATH`. Existing scripts have not
  been migrated to this yet, so plenty still rely on ambient `PATH` —
  bring a script into compliance when you're already touching it, rather
  than as a drive-by change, same as other pre-existing-convention gaps.
- A directory that doesn't match one of the four kinds (and isn't a
  group of such directories) breaks evaluation for the whole flake, not
  just that directory; the error names the offending path. Nested
  groups throw the same way — grouping is one level deep only.
- Every script/lib/source-function/group name must be unique across all
  of `scripts/`, not just within its own kind or its own group — a
  clash throws, naming both colliding paths.
- `vendor-hash.nix` must be updated whenever a Go script's dependencies
  change, or its build will fail with a hash mismatch.
- The Go `version = "0.1.0"` in `flake.nix` is a placeholder; it has no
  release/versioning meaning.
- `x86_64-darwin` is excluded from the flake's systems; scripts should
  still be written to work on both Linux and macOS (the other darwin
  variant). A script that only works on macOS (`finish-setup`,
  `linux-builder-clean`) is still built and shellchecked for every system,
  so it can be installed from `inputs.scripts.packages.${pkgs.system}` on
  `aarch64-darwin` hosts only.
- Scripts that only work in a specific environment (e.g. the agent
  sandbox, NixOS hosts) should document that constraint in their own
  `README.md`.
- The persona launchers pull their secrets from KeePass via
  `keepass-retrieve-secret`, with one deliberate exception:
  `LLAMA_API_KEY` is read straight from the host's agenix-decrypted secret
  file (`/run/agenix/llama-server-key`), because `big-boi-desktop`'s
  `llama-server` unit consumes that same agenix secret and the token must
  stay one copy. Both are declared as `secrets` entries in a persona's
  `launch.json` (`nix/agentic-ai-stack/personas/<name>/launch.json`), which
  the stack launcher applies; this flake only supplies the
  `keepass-retrieve-secret` leaf those entries name. A new launcher secret
  follows KeePass unless it is also consumed on the server side of a service,
  in which case declare it in
  `nix/mono-flake/modules/roles/universal/personal-development.nix` and read
  the agenix-decrypted file via a `cat`-source secret instead. A missing or
  empty secret file is a hard error naming the fix, never a KeePass fallback
  or a generated placeholder.
- Known `source.sh` files that don't follow the rules above:
  `context-cd` and `context-activate-context` call `exit` instead of
  `return` (and `context-activate-context`'s function isn't namespaced
  to match its directory name). Bringing them into compliance is out of
  scope here but should be done as part of any future work that touches
  either file. More generally, existing scripts may predate current
  conventions — bring a script into compliance when you're already
  touching it, rather than as a drive-by change.

## The staging teardown's backup gate

`staging-cluster-teardown` is not only a helper caller: before it stops
anything it runs a fail-closed backup gate over the cluster it is about to
delete. The contract — what counts as enrolled, what the gate writes, what it
refuses, and what a pass does not mean — is
[`scripts/staging-cluster-teardown/README.md`](scripts/staging-cluster-teardown/README.md).
Its one way past the gate is `--skip-backup`, an explicit opt-in that skips the
backup, the restore index, the wrapper pair and the audit ledger and nothing
else: the status check and the identity check still run, and a failed gate is
never converted into a skip. The flag is a bare token on purpose — the shared
`args-and-help` parser sets a flag whatever value a `--long=value` spelling
carries, so the script refuses every valued spelling of its own before parsing
rather than let `--skip-backup=false` read as consent.

The gate is not the first thing asked of the host. The helper's read-only
`status` subcommand runs before it and before a kubeconfig is needed, and its
answer decides whether the run has anything to do: only a server that is not up,
no leftover rke2 process and neither data directory present lets the run exit 0
as "already torn down", and only a server that is up lets it reach the gate. A
stopped server with data left, an unreadable answer, or a helper predating the
subcommand ends the run with nothing stopped and nothing deleted. The helper's
classification is in `nix/mono-flake`'s `staging-rke2.nix`; its own fixture runs
that exact body against stubs.

Five properties of the gate matter when changing it:

- **The cluster is identified by the machine, not by a name.** The gate's first
  step asks the host at `--target`, over ssh, for the names it answers to and the
  addresses it holds; the context's API server host has to be exactly one of those,
  and the node has to agree from its own end. No name is shortened, given a domain
  or resolved into another to make a pair match, so the aliases accepted are only
  the ones the machine reports about itself. See the README's "Identity".
- **Nothing is stopped before the gate returns 0.** The helper's `stop` and
  `teardown` are reachable only after it, and every failure path exits without
  them; the `test.sh` harness asserts exactly that on every failing case. With
  `--skip-backup` the gate is not reached at all, but the status and identity
  checks before it still are, so that flag removes the backup proof and never
  the identification of what is being destroyed.
- **One 30-minute deadline.** Every wait draws on
  `remaining_seconds`, so no single step can extend the budget. The harness
  shortens it with `STAGING_CLUSTER_TEARDOWN_GATE_DEADLINE` and the poll cadence
  with `STAGING_CLUSTER_TEARDOWN_POLL_INTERVAL`; neither knob changes what is
  checked. An index read that does not parse is retried inside that budget, never
  accepted and never granted time of its own; a document that parses but does not
  describe this environment and this backup stays fatal on the first read.
- **The gate never infers anything.** It runs each enrolled `RecurringJob`
  through the `Job` it clones from that job's own `CronJob`, then requires the
  `Backup` CR that run produced, reading every field it relies on back off the
  object; an older, a concurrent or another run's backup can never satisfy it.
  It writes no `Snapshot` or `Backup` CR, and no `RecurringJob` label either: the
  attribution a backup carries is Longhorn's own.
- **Its Longhorn and restore-path vocabulary comes from the repository, not from
  memory**: the enrollment labels from
  `kubernetes/helm-charts/applications/rclone-bridge/README.md`, the index schema
  and wrapper labels from `functions/restore-scanner/internal/{restoreindex,
csireconcile}`, and the ledger shape from
  `nix/custom-images/images/pvc-restore-audit/internal/ledger`. A field that
  changes there changes what the gate asserts.

## Clearing a namespace (`kubernetes-clear-namespace`)

`scripts/kubernetes/kubernetes-clear-namespace` does the same job as the
standalone `clear-namespace` heredoc `nix/mono-flake`'s
`modules/roles/universal/kubernetes-admin.nix` carries (that definition is
removed in the accompanying mono-flake change): delete every deletable
namespaced resource type in one namespace with `kubectl delete --all`, leaving
the namespace object itself in place. Three properties are new and are what a
change to it must preserve:

- **The context is confirmed, then pinned.** `kubectl config current-context` is
  read once, the context and namespace are printed, and an interactive `y`/`yes`
  is required before anything is deleted. Every later call carries
  `--context <that context>`, so a context switch after the prompt cannot
  redirect the deletions. An absent or empty context, end of input, and a
  refusal all exit non-zero before any API call past the context lookup.
- **Discovery is the whole work list, and a failed one is fatal.** The types come
  from `kubectl api-resources --verbs=delete --namespaced=true -o name`, sorted;
  if that call fails the run stops rather than deleting nothing quietly or
  guessing types. A single failed deletion is collected, the remaining types are
  still attempted, and the run then exits non-zero naming them.
- **`KUBERNETES_CLEAR_NAMESPACE_KUBECTL` redirects every call at a stub** — the
  same test-only override `staging-cluster-teardown` and `backup-stack-tests`
  use, and what lets `test.sh` cover help, the missing argument, refusal and end
  of input, absent and empty context, an unreadable namespace, a failed
  discovery, the successful delete order with the context pinned on every call,
  and one failing resource type without touching a cluster. The harness is
  untracked while the dispatch that adds it runs, so the dispatch's own check
  builds `run.sh` only; the harness is covered from the next run after staging.

`kubectl` is a `${EXE_kubectl}` runtime-dependency placeholder; `sort` is the
ambient coreutils the rest of this flake already relies on. The command is not
installed by any host yet: wiring it in means deleting the mono-flake's own
definition, installing `inputs.scripts.packages.${pkgs.system}.kubernetes-clear-namespace`
from the same `environment.systemPackages`, and bumping the `scripts` input to a
revision containing this package — a stale pin evaluates clean (`host-evaluation`
never forces `environment.systemPackages`) and fails only on a real host build.

## Validating a mono flake (`mono-flake-validate`)

`scripts/mono-flake/mono-flake-validate` builds every host toplevel and every
check derivation a mono flake exports. Its Nix-facing half — discovery reads,
configuration parsing and builder matching — is the
`mono-flake-validate-capability` lib beside it (`#include`d, so the split has no
runtime meaning); the script keeps the CLI, the target table, the build
scheduler and the summary. The user-facing contract is
[README.md](README.md#validating-a-mono-flake); what matters when changing it:

- **Discovery is `nix eval` per level, and never a guess.** Host identities come
  from `.#nixosConfigurations` and `.#darwinConfigurations` (`--apply
  builtins.attrNames`), check identities from `.#checks` and then
  `.#checks.<system>`; each target's requirements come from a separate
  `--apply 'd: { system = d.system; features = d.requiredSystemFeatures or null; }'`
  on that target's own derivation. A failed evaluation is a `discovery error`
  category of its own: it names the last line of Nix's stderr, it does not stop
  the other targets, and it makes the run exit non-zero.
- **Attribute names are quoted, never interpolated raw.** A name matching
  `[A-Za-z_][A-Za-z0-9_-]*` goes into the attribute path bare; everything else
  becomes a Nix double-quoted attribute name with `\` and `"` escaped, so a host
  called `odd host` or a check called `check.with.dots` is not read as a nested
  attribute path. The flake is always resolved to an absolute path
  (`cd` plus `pwd`, logical so a fixture path stays byte-identical), so no
  installable argument can ever be read as an option.
- **Capability is the target's system plus its features, on both sides.** Local
  systems are `system` plus `extra-platforms`, local features
  `system-features`. One remote builder is one `builders` entry — `uri systems
  key max-jobs speed supported-features mandatory-features public-host-key`,
  systems and features comma-separated — and matches when it lists the target's
  system, provides every required feature, and `mandatory` requires nothing the
  target does not declare. `@file` entries are read; `@` alone means
  `/etc/nix/machines`.
- **Undeterminable means fatal, never "unsupported".** A `nix config show`
  (falling back to `nix show-config`) failure, an unreadable `@file`, a
  `builders` entry with no parsable systems list, or a line with more than
  eight fields (which cannot be one machine, so the value's machine boundaries
  are ambiguous) all abort before discovery with a `cannot determine builder
  capability` message and nothing built. Two outcomes stay apart on purpose: no
  builder provides a target (skip, success) versus the configuration cannot be
  read (error).
- **Unknown features warn and build.** If Nix does not expose
  `requiredSystemFeatures`, that target is matched by system only, one warning
  names how many targets were affected, and a wrong guess surfaces as a build
  failure rather than as a skip.
- **Builds are self-scheduled and never re-configured.** Every buildable target
  gets its own `nix build --no-link`, at most `--max-parallel` at a time
  (default: `nproc`, then `sysctl -n hw.ncpu`, then 4), one subshell per target
  writing a status file. Nix's own builder, substituter and `max-jobs` settings
  are untouched. Interrupts kill the started builds, remove the log directory
  and exit 130.
- **The flake-level phase cannot build.** `nix flake check --no-build
  --all-systems <flake>` evaluates every declared system's checks and builds
  none of them — which is what keeps a foreign-system check from becoming a
  failure in the phase that is supposed to skip it. Its failure is reported as
  a `flake check:` line and makes the run non-zero.
- **`MONO_FLAKE_VALIDATE_NIX` is a harness knob, not a runtime option.** It
  replaces the `nix` runtime dependency so
  `scripts/mono-flake/mono-flake-validate/test.sh` can run a fixture `nix` that
  answers `config show`, `eval`, `build` and `flake check` from a `mktemp -d`
  table, counts its own concurrency with an `mkdir` lock, and can fail a named
  target. That fixture, the fixture tables it answers from and the harness's
  assertion helpers are the `mono-flake-validate-harness` lib beside it
  (`#include`d by the harness only, so no harness file outgrows a readable
  length). The harness covers local, `extra-platforms` and builder matches,
  feature shortfalls on both sides, an absent `requiredSystemFeatures`, unknown
  configuration, unreadable and ambiguous `builders`, discovery errors, build
  failures, a failed flake-level check, skip-only success, attribute quoting,
  `--max-parallel` 1 and 2, `--log-dir` retention, temporary cleanup, and the
  flake path both given and defaulted (absolute and relative). It never calls
  Nix, Git or the network, and as with every `test.sh`, a harness untracked at
  dispatch time is not built by that dispatch.

## The UTM macOS test VM (`utm-macos-*`)

Eleven libs and two runnable leaves under `scripts/utm/`: the implementation
libs, plus the harness libs the two leaves' `test.sh` include (the end-to-end
leaf keeps extra scenarios in `utm-macos-e2e-share-cases`,
`utm-macos-e2e-readiness-cases`, `utm-macos-e2e-bridge-cases` and
`utm-macos-e2e-endpoint-cases`). The user-facing contract is
[README.md](README.md#a-throwaway-macos-test-vm)
and the leaf README beside `utm-macos-test/run.sh`; what matters when changing
them:

- **Every lib is `#include`d, never sourced, and nothing in a lib exits.**
  `utm-macos-automation` is one AppleScript snippet per action (tagged in its
  first line, which the fixture `osascript` dispatches on), `utm-macos-test-support`
  the state file, host facts and ownership checks, `utm-macos-lifecycle` the
  bridged-network configuration of a stopped clone, start and IPv4 readback,
  `utm-macos-guest` first-boot provisioning plus the keystrokes that run the
  bootstrap, `utm-macos-share` the per-run shared directory, `utm-macos-endpoint`
  the records the guest publishes into it, and `utm-macos-monitor` the SSH
  monitor.
- **A function whose stdout is captured must print its diagnostics to stderr.**
  `print_error`, `print_status` and `print_warning` all write to stdout, so a
  lib function called as `value="$(f ...)"` loses everything it reports unless
  it appends `>&2` — exactly as `utm_bridge_*`, `utm_vm_wait_ipv4` and
  `utm_endpoint_read_*` do. A refusal that silently disappears is worse than a
  wrong exit status, because the run log then blames the caller.
- **Only the fresh clone is bridged, and only before its first boot.**
  `utm_bridge_select_interface` takes `--bridge-interface` /
  `UTM_MACOS_E2E_BRIDGE_INTERFACE` when given, otherwise reads the interface
  carrying the host's default route (`route -n get default`, with
  `UTM_MACOS_E2E_ROUTE` pointing the harness at a fixture), and refuses
  anything that is not a plausible non-loopback interface name before a clone
  exists. `utm_bridge_configure_clone` then requires the clone to be stopped,
  requires exactly one network interface by UTM's own readback, sets bridged
  mode plus the host interface, writes the configuration back, and requires the
  readback to agree. The template, the host's DNS and the host's own network
  configuration are never touched.
- **The guest's host key is asked for by the guest itself, and never taken from
  the network.** UTM has been observed to keep reporting a stale shared-network
  address for a clone that is really on the bridged network, so UTM's address
  view is not used on this path at all. The fixed bootstrap opens one bare TCP
  connection to `127.0.0.1:22` (`/dev/tcp`, bounded, no data) which is what asks
  a socket-activated `sshd` to create its host key; it then waits boundedly for
  both `/etc/ssh/ssh_host_ed25519_key.pub` and a usable IPv4 address on the
  guest's own default-route interface, and publishes them as one record through
  the share by temporary file and rename. That record carries the share's
  two-line run marker, so a stale or foreign one is refused, and the reader
  rejects missing, malformed, loopback, link-local, unspecified and reserved
  addresses outright. Trust stays where it was: the key comes from the private
  per-run share and is pinned with `StrictHostKeyChecking=yes`. Missing or
  unreadable must still end in `failed-sshd-trigger`, `failed-no-host-key` or
  `failed-no-guest-address`, never in a partial record.
- **The wait before the guest's GUI is one fixed delay, not a readiness test.**
  `UTM_MACOS_E2E_GUI_SETTLE_SECONDS` (default 60) is slept once, after
  provisioning and before the first keystroke, and the log line says it is not
  evidence that the desktop is ready; the per-action settle
  (`UTM_MACOS_E2E_SETTLE_SECONDS`, default 3) is a separate setting and stays in
  force between the GUI actions. Both are whole seconds and validated, and
  neither may grow into a readiness claim without an actual detector.
- **The Full Disk Access step is manual and gates the bootstrap.** A fresh
  clone's Terminal is denied the paths the installer and Home Manager
  activation write to until a human grants it Full Disk Access in the guest, so
  `utm_guest_open_full_disk_access` types the fixed
  `open 'x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles'`
  into the guest Terminal and `run.sh` speaks and prints
  `UTM_GUEST_FULL_DISK_ACCESS_MESSAGE` — exactly five words — then requires
  `utm_confirm` to answer `UTM_GUEST_FULL_DISK_ACCESS_PROMPT`, whose default is
  no. A refusal, an empty answer or an end of input exits before the bootstrap
  is typed and before anything connects; `utm_guest_open_terminal` then brings
  Terminal back, so the bootstrap is typed into a terminal rather than the
  settings app it replaced. Nothing here grants, pre-authorizes or bypasses the
  privacy setting, and UTM accepting a keystroke is never read as evidence that
  the pane opened or that access was granted. `utm-macos-e2e-readiness-cases`
  covers the typed order, the speech and `--no-say`, and each refusal.
- **The monitor's bounds are wall-clock, and a change must keep them so.**
  `utm_monitor_wait` sets `MONITOR_DEADLINE` from `SECONDS`, re-checks it round
  every probe, shortens each sleep to the remaining budget, and hands `ssh` a
  `ConnectTimeout`/`ServerAliveInterval` derived from that same remainder, so
  time spent inside a hung connection counts against the deadline. A zero or
  fractional poll interval or timeout is refused, not clamped: the previous
  shape, which advanced a counter by the poll interval, could not terminate
  when the interval was zero.
- **The monitored command's exit status means "it ran", nothing else.**
  `utm_monitor_probe_command` prints the guest's phases and then the tails of
  the two logs; each tail tolerates a missing file (`2>/dev/null || true`).
  Without that, a run whose guest had already reported `failed-installer-fetch`
  looked like a transport failure until `finish-setup.log` existed, and the
  monitor waited for hours on a dead run. A connection that really fails still
  comes back as ssh's own nonzero status, which is the only signal the monitor
  reads as an error. `utm-macos-e2e-endpoint-cases` replays the generated command
  under a real shell to keep this true.
- **Success needs two independent pieces of evidence.** The guest command
  prints `bootstrap=`, `finish=` and `ok=` where `ok=yes` means
  `finish-setup.ok` carries this run's `run=<id>` and `completed=finish-setup`,
  `ok=invalid` means it does not. `ok=yes` is only a success when the phases
  also read `installer-succeeded` and `setup-succeeded`; a marker never
  overrides a failed phase. `utm-test-finish` (in the mono flake) is what
  writes that marker, so the two must change together. A run that ends with
  `monitor_rc=1` speaks exactly `Install failed`: the guest phases and logs it
  printed are the diagnosis, so that announcement carries none of its own.
  The success and timeout announcements keep their own wording.
- **Cleanup takes the authorized root as an argument and proves ownership.**
  `utm_share_cleanup <root> <dir>` accepts only `utm-macos-e2e.XXXXXX` (with a
  two-line run marker) or `ssh.XXXXXX` (with its single pinned known_hosts)
  directly under that root, after lstat-style checks for symlinks, ownership
  and mode `0700`, then renames before deleting. Negative cases are the point:
  unrelated owned directories, foreign roots, symlinks and malformed markers
  must be refused with nothing removed.
- **The harnesses are checks in the aggregate, so they must terminate and pass
  without a host.** Both drive the built leaf against mocks in
  `SCRIPT_SOURCE_DIR`; `utm-macos-e2e-harness` additionally caps every
  `e2e_run` with the coreutils `${PKG_coreutils}/bin/timeout` placeholder, so a
  script that stops returning fails its scenario instead of hanging the build.
