{
  description = "Shared scripts and Go binaries, auto-detected from ./scripts";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      ...
    }:
    let
      scriptsDir = ./scripts;
      lib = nixpkgs.lib;
      scriptKinds = [
        "run.sh"
        "source.sh"
        "lib.sh"
      ];

      # Rewrites "./foo" to "<dir>/foo", but only where "./" starts a path
      # token (after whitespace, a quote, "(" or "="). A bare "./" replace
      # would also corrupt "../foo" into "..<dir>/foo".
      rewriteLocalPaths =
        dir:
        builtins.replaceStrings
          [
            "\n./"
            " ./"
            "\t./"
            "\"./"
            "'./"
            "(./"
            "=./"
          ]
          [
            "\n${dir}/"
            " ${dir}/"
            "\t${dir}/"
            "\"${dir}/"
            "'${dir}/"
            "(${dir}/"
            "=${dir}/"
          ];

      # Identifies which kind a script directory is (or null if it's a go
      # module / something else), reads its one script file, and rewrites
      # local "./" paths to that directory's store path -- but only if there
      # are other files in the dir worth pointing at, so bare scripts don't
      # pull in an unnecessary store copy. A sibling test.sh is deliberately
      # NOT such an "extra" file: adding a test harness must never change a
      # leaf's production text by switching the rewrite on.
      readDirScript =
        dir:
        let
          entries = builtins.readDir dir;
          kind = lib.findFirst (k: builtins.hasAttr k entries) null scriptKinds;
        in
        if kind == null then
          null
        else
          let
            text = builtins.readFile (dir + "/${kind}");
            extras = lib.filterAttrs (n: _: n != kind && n != "test.sh") entries;
            hasExtras = extras != { };
          in
          {
            inherit kind;
            text = if hasExtras then rewriteLocalPaths dir text else text;
          };

      # Fetch + assert the expected kind, for callsites that require a specific one.
      readDirScriptOfKind =
        expectedKind: dir:
        let
          script = readDirScript dir;
        in
        assert lib.assertMsg (
          script != null && script.kind == expectedKind
        ) "expected ${dir} to contain ${expectedKind}";
        script.text;

      # ---- Discovery -------------------------------------------------------
      # Layout (one level of grouping at most):
      #
      #   scripts/<name>/{go.mod|run.sh|lib.sh|source.sh}          -> standalone
      #   scripts/<group>/<name>/{go.mod|run.sh|lib.sh|source.sh}  -> member of <group>
      #
      # A directory with none of the marker files directly inside it is a group.
      # Names are always the leaf directory name, never prefixed by the group.
      subdirs = dir: builtins.attrNames (lib.filterAttrs (_: t: t == "directory") (builtins.readDir dir));

      classifyDir =
        dir:
        let
          has = f: builtins.hasAttr f (builtins.readDir dir);
        in
        if has "go.mod" then
          "go"
        else if has "run.sh" then
          "shell"
        else if has "lib.sh" then
          "lib"
        else if has "source.sh" then
          "source"
        else
          "group";

      # Optional sibling test.sh: both the opt-in marker and the harness source
      # for a per-leaf "<name>-test" check (see mkScripts). It is deliberately
      # not one of `scriptKinds`, so it never changes a leaf's kind, package,
      # group, devShell, or overlay entry -- only whether a test check exists.
      mkEntry = group: dir: name: {
        inherit name dir group;
        kind = classifyDir dir;
        hasTest = builtins.pathExists (dir + "/test.sh");
      };

      # Flat list of { name, dir, group (null | string), kind }.
      # Directories nested inside a group that aren't themselves one of the
      # four recognized script kinds (kind == "group", meaning: a further
      # unmarked directory) are not recursed into -- nested groups aren't
      # supported -- and throw a clear error naming the offending path
      # instead of being silently dropped.
      entries = lib.concatMap (
        name:
        let
          dir = scriptsDir + "/${name}";
          kind = classifyDir dir;
        in
        if kind == "group" then
          map (
            m:
            let
              entry = mkEntry name (dir + "/${m}") m;
            in
            if entry.kind == "group" then
              throw "scripts/${name}/${m}: unrecognized directory (none of go.mod, run.sh, lib.sh, source.sh; nested groups are not supported)"
            else
              entry
          ) (subdirs dir)
        else
          [ (mkEntry null dir name) ]
      ) (subdirs scriptsDir);

      ofKind = kinds: lib.filter (e: builtins.elem e.kind kinds) entries;
      pkgEntries = ofKind [
        "go"
        "shell"
      ];
      libEntries = ofKind [ "lib" ];
      sourceEntries = ofKind [ "source" ];

      # Only groups that actually contain a runnable script get a bundle.
      groupNames = lib.unique (map (e: e.group) (lib.filter (e: e.group != null) pkgEntries));

      # Global uniqueness across every kind of name flake.nix hands out:
      # scripts, go packages, libs, source functions, and group names. Named
      # one check so a script/lib/source-function can't silently shadow a
      # group (or each other) across directories; the error names both
      # colliding paths, not just the shared name.
      namedForUniqueness =
        map (e: {
          inherit (e) name;
          path = toString e.dir;
        }) (pkgEntries ++ libEntries ++ sourceEntries)
        ++ map (g: {
          name = g;
          path = toString (scriptsDir + "/${g}");
        }) groupNames;

      globalDuplicateMessages =
        let
          byName = lib.groupBy (e: e.name) namedForUniqueness;
          dups = lib.filterAttrs (_: es: lib.length es > 1) byName;
        in
        lib.mapAttrsToList (name: es: "'${name}': " + lib.concatMapStringsSep " vs. " (e: e.path) es) dups;

      checkGlobalUnique =
        lib.assertMsg (globalDuplicateMessages == [ ])
          "scripts/: duplicate name(s) across scripts, go packages, libs, source functions, and groups:\n  ${lib.concatStringsSep "\n  " globalDuplicateMessages}";

      # Libs are addressed globally by directory name, regardless of group.
      libByName = lib.listToAttrs (map (e: lib.nameValuePair e.name e) libEntries);

      # Discovers an external library directory, laid out like scripts/libs/:
      # one subdirectory per library, each holding a lib.sh. Non-directory
      # entries are ignored, so a README can sit next to the libs, and
      # discovery is deterministic because builtins.readDir's attributes are
      # sorted by name. `name` only labels errors. Entries are the same shape
      # as libByName's (`dir`), so both kinds resolve through one lookup.
      discoverLibraryDir =
        name: dir:
        let
          libNames = builtins.attrNames (
            lib.filterAttrs (_: type: type == "directory") (builtins.readDir dir)
          );
          mkLib =
            libName:
            let
              libDir = dir + "/${libName}";
            in
            if builtins.pathExists (libDir + "/lib.sh") then
              lib.nameValuePair libName { dir = libDir; }
            else
              throw "scripts/${name}: custom library directory ${dir}: entry '${libName}' is not a lib (a custom lib is a directory holding a lib.sh)";
        in
        lib.listToAttrs (map mkLib libNames);

      # Pulls `#include <name>` directives out of a script's text, in order.
      # Must start the line at column 0 -- no leading whitespace and no "# "
      # prefix -- so prose referencing "#include" inside an ordinary comment
      # (e.g. "# Usage: declare \"#include foo\"") does not match.
      parseIncludes =
        text:
        let
          lines = lib.splitString "\n" text;
          matches = map (l: builtins.match "#include ([A-Za-z0-9_-]+)[[:space:]]*" l) lines;
        in
        map builtins.head (builtins.filter (m: m != null) matches);

      # Extracts function names a script/lib text defines, best-effort, for
      # the duplicate-definition check below. Matches "name()" and
      # "function name" starting at column 0 (no leading whitespace -- this
      # is a textual scan, not a parser, so indented/conditional function
      # definitions are missed, which is an accepted limitation).
      parseFunctionNames =
        text:
        let
          lines = lib.splitString "\n" text;
          tryMatch =
            l:
            let
              m1 = builtins.match "([A-Za-z0-9_:.-]+)[[:space:]]*\\(\\).*" l;
              m2 = builtins.match "function[[:space:]]+([A-Za-z0-9_:.-]+).*" l;
            in
            if m1 != null then m1 else m2;
          matches = map tryMatch lines;
        in
        map builtins.head (builtins.filter (m: m != null) matches);

      # Resolves the transitive closure of `#include` directives for a
      # script, in dependency-first (post-order) order, each lib emitted at
      # most once, and checks for cycles and duplicate function definitions
      # along the way. `name` is the owning script's name (used only for
      # error messages); `text` is its already-read run.sh/lib.sh text (lib
      # texts for included libs are read internally via readDirScriptOfKind,
      # which keeps the existing `./` rewrite).
      #
      # This is also the flake's exported assembler (lib.assembleScript, see
      # README.md), so it takes one extra optional argument for consumers
      # outside this flake: `customLibraryDir`, a directory of extra libs in
      # the scripts/libs/ layout (<library-name>/lib.sh, one directory per
      # lib). Those libs join the built-in set for that call only, and may
      # `#include` built-in libs as well as each other. A custom lib may not
      # reuse a built-in lib's name: that throws, naming both directories,
      # rather than silently overriding a built-in lib. Omitted or null means
      # built-in libs only -- exactly the internal build behaviour.
      #
      # Implemented as a pure depth-first walk via a left fold over each
      # node's own includes, threading a `state = { done, order, funcs }`
      # accumulator (done: lib names already emitted; order: closure text in
      # emission order; funcs: list of { name, desc } already seen, for the
      # duplicate check) plus a `path` stack (lib names currently being
      # visited, for cycle detection) through the recursion. `pure`,
      # independent of `pkgs` -- works on text only.
      assembleScript =
        {
          name,
          text,
          customLibraryDir ? null,
        }:
        let
          customLibraryDir' = if customLibraryDir == null then null else toString customLibraryDir;

          # Libs visible to this call: the built-in set, plus the custom
          # directory's libs when one was given. Validated eagerly by the
          # `builtins.seq` below, so a malformed custom directory or a name
          # collision fails even when `text` includes nothing.
          librarySet =
            if customLibraryDir' == null then
              libByName
            else
              let
                customLibs = discoverLibraryDir name customLibraryDir';
                collisions = builtins.attrNames (lib.intersectAttrs libByName customLibs);
              in
              if collisions != [ ] then
                throw "scripts/${name}: custom library directory ${customLibraryDir'} defines name(s) that are already built-in libs; a custom lib may not override a built-in one:\n  ${
                  lib.concatStringsSep "\n  " (
                    map (
                      n: "'${n}': built-in ${toString libByName.${n}.dir} vs. custom ${toString customLibs.${n}.dir}"
                    ) collisions
                  )
                }"
              else
                libByName // customLibs;

          # Finds the index of `x` in list `l`, or null if absent.
          indexOf =
            l: x:
            let
              go =
                i: rest:
                if rest == [ ] then
                  null
                else if builtins.head rest == x then
                  i
                else
                  go (i + 1) (builtins.tail rest);
            in
            go 0 l;

          # Records each function name `text` defines against `state.funcs`,
          # throwing if any was already defined by a different source.
          # `sourceId` is null for the top-level script, or a lib name.
          addFuncs =
            state: sourceId: sourceText:
            let
              sourceDesc = if sourceId == null then "script" else "lib '${sourceId}'";
              step =
                st: fname:
                let
                  prior = lib.findFirst (f: f.name == fname) null st.funcs;
                in
                if prior != null then
                  throw "scripts/${name}: function '${fname}' defined in both ${prior.desc} and ${sourceDesc}"
                else
                  st
                  // {
                    funcs = st.funcs ++ [
                      {
                        name = fname;
                        desc = sourceDesc;
                      }
                    ];
                  };
            in
            lib.foldl' step state (parseFunctionNames sourceText);

          # Depth-first, post-order visit of one included lib: resolves its
          # own `#include`s first (dependencies before dependents), then
          # records its functions and appends its text, unless it's already
          # in `state.done`. `includerDesc` names whoever declared this
          # include, for the missing-lib error. `path` is the stack of lib
          # names currently being visited, for cycle detection.
          visitLib =
            state: path: includerDesc: libName:
            if builtins.elem libName state.done then
              state
            else if builtins.elem libName path then
              let
                idx = indexOf path libName;
                cycle = (lib.sublist idx (builtins.length path - idx) path) ++ [ libName ];
              in
              throw "scripts/${name}: include cycle: ${lib.concatStringsSep " -> " cycle}"
            else
              let
                libEntry =
                  librarySet.${libName}
                    or (throw "scripts/${name}: ${includerDesc} includes '${libName}' which does not match any lib.sh directory${
                      lib.optionalString (
                        customLibraryDir' != null
                      ) " (searched the built-in scripts/ libs and ${customLibraryDir'})"
                    }");
                libText = readDirScriptOfKind "lib.sh" libEntry.dir;
                deps = parseIncludes libText;
                newPath = path ++ [ libName ];
                state1 = lib.foldl' (st: d: visitLib st newPath "lib '${libName}'" d) state deps;
                state2 = addFuncs state1 libName libText;
              in
              state2
              // {
                done = state2.done ++ [ libName ];
                order = state2.order ++ [ (libText + "\n") ];
              };

          initState = {
            done = [ ];
            order = [ ];
            funcs = [ ];
          };
          topIncludes = parseIncludes text;
          stateAfterIncludes = lib.foldl' (st: d: visitLib st [ ] "the script" d) initState topIncludes;
          finalState = addFuncs stateAfterIncludes null text;
        in
        # seq validates the library set (custom directory layout, name
        # collisions) before any assembled text is handed back.
        builtins.seq librarySet (lib.concatStrings finalState.order + text);

      # ---- Runtime dependency placeholders -------------------------------
      # Resolves a `${PKG_<name>}` / `${EXE_<name>}` placeholder's `<name>` to
      # a package under `pkgs`, by splitting on "__" into attribute path
      # segments (bash identifiers can't contain "." or "-"). Each segment is
      # looked up first literally, then with "_" replaced by "-"; if both
      # exist it's ambiguous, if neither exists it's unknown -- both throw,
      # naming `scriptName` and the attempted dotted attr path.
      resolvePlaceholderPackage =
        pkgs: scriptName: name:
        let
          segments = lib.splitString "__" name;
          step =
            acc: seg:
            let
              attrs = acc.value;
              hasLiteral = builtins.hasAttr seg attrs;
              altSeg = builtins.replaceStrings [ "_" ] [ "-" ] seg;
              hasAlt = altSeg != seg && builtins.hasAttr altSeg attrs;
              attemptedPath = lib.concatStringsSep "." (acc.path ++ [ seg ]);
            in
            if hasLiteral && hasAlt then
              throw "scripts/${scriptName}: \${PKG_${name}}/\${EXE_${name}} is ambiguous: both pkgs.${
                lib.concatStringsSep "." (acc.path ++ [ seg ])
              } and pkgs.${lib.concatStringsSep "." (acc.path ++ [ altSeg ])} exist"
            else if hasLiteral then
              {
                value = attrs.${seg};
                path = acc.path ++ [ seg ];
              }
            else if hasAlt then
              {
                value = attrs.${altSeg};
                path = acc.path ++ [ altSeg ];
              }
            else
              throw "scripts/${scriptName}: \${PKG_${name}} refers to unknown package '${attemptedPath}'";
          result = lib.foldl' step {
            value = pkgs;
            path = [ ];
          } segments;
        in
        result.value;

      # `lib.getExe`, but throwing a clear error instead of silently falling
      # back to the derivation name when `meta.mainProgram` is unset.
      getExeChecked =
        scriptName: name: pkg:
        if (pkg.meta.mainProgram or null) == null then
          throw "scripts/${scriptName}: \${EXE_${name}} refers to a package with no meta.mainProgram set, so its main executable can't be determined"
        else
          lib.getExe pkg;

      # Scans already-assembled script text for `${PKG_<name>}` /
      # `${EXE_<name>}` placeholders and substitutes each with the resolved
      # package's store path (PKG) or main executable (EXE), via
      # `builtins.split` + `lib.concatStrings` so the result keeps Nix string
      # context -- i.e. referencing `${pkg}` here forces `pkg` into the
      # runtime closure exactly like `"${pkgs.foo}"` would in any other Nix
      # string, with no `unsafeDiscardStringContext` and no build-time sed.
      # `name` is the owning script, used only for error messages. Returns
      # `{ text; packages }`, where `packages` is the de-duplicated list of
      # every package referenced by a placeholder (for `runtimeInputs`).
      # `overrides` maps a placeholder name to the package it resolves to
      # INSTEAD of the nixpkgs attribute of that name: that is how a harness
      # gets a build-time variant of a script wired to fixture stubs (see
      # `mkTest`), while the shipped script keeps its real dependencies and
      # offers no runtime override at all.
      # Pulled out as its own small function (independent of `assembleScript`,
      # which stays pure text) so it can be exported for other flakes later.
      substitutePackages =
        {
          pkgs,
          name,
          text,
          overrides ? { },
        }:
        let
          placeholderRegex = "[$][{](PKG|EXE)_([A-Za-z0-9_]+)[}]";
          parts = builtins.split placeholderRegex text;
          step =
            state: part:
            if builtins.isList part then
              let
                kind = builtins.elemAt part 0;
                placeholderName = builtins.elemAt part 1;
                pkg =
                  if builtins.hasAttr placeholderName overrides then
                    overrides.${placeholderName}
                  else
                    resolvePlaceholderPackage pkgs name placeholderName;
                replacement = if kind == "PKG" then "${pkg}" else getExeChecked name placeholderName pkg;
              in
              {
                pieces = state.pieces ++ [ replacement ];
                packages = state.packages ++ [ pkg ];
              }
            else
              state
              // {
                pieces = state.pieces ++ [ part ];
              };
          result = lib.foldl' step {
            pieces = [ ];
            packages = [ ];
          } parts;
        in
        {
          text = lib.concatStrings result.pieces;
          packages = lib.unique result.packages;
        };

      # Builds { packages, leaves, libChecks, sourceChecks } for a given
      # `pkgs`. Kept independent of `system` so it can be reused both
      # per-system (eachDefaultSystem) and inside the overlay (which only has
      # `final`/`prev`, not a bound `pkgs`).
      mkScripts =
        pkgs:
        let
          mkGo =
            e:
            let
              files = builtins.readDir e.dir;
              hasSum = builtins.hasAttr "go.sum" files;
              vendorHashFile = e.dir + "/vendor-hash.nix";
            in
            pkgs.buildGoModule {
              pname = e.name;
              version = "0.1.0";
              src = e.dir;
              proxyVendor = true;
              # No go.sum means no external deps, so no vendor FOD is needed.
              # Otherwise use the pinned hash if present, else fail loud with
              # fakeHash so `nix build` / `nix-update` can tell you the real one.
              vendorHash =
                if !hasSum then
                  null
                else if builtins.pathExists vendorHashFile then
                  import vendorHashFile
                else
                  lib.fakeHash;
            };

          mkShell =
            e:
            let
              assembled = assembleScript {
                name = e.name;
                text = readDirScriptOfKind "run.sh" e.dir;
              };
              substituted = substitutePackages {
                inherit pkgs;
                name = e.name;
                text = assembled;
              };
            in
            pkgs.writeShellApplication {
              name = e.name;
              text = substituted.text;
              runtimeInputs = substituted.packages;
            };

          # Individual scripts, flat: packages.<script>
          leaves = lib.listToAttrs (
            map (e: lib.nameValuePair e.name (if e.kind == "go" then mkGo e else mkShell e)) pkgEntries
          );

          # One bundle per group: packages.<group>
          groups = lib.listToAttrs (
            map (
              g:
              lib.nameValuePair g (
                pkgs.symlinkJoin {
                  name = g;
                  paths = map (e: leaves.${e.name}) (lib.filter (e: e.group == g) pkgEntries);
                }
              )
            ) groupNames
          );

          libChecks = lib.listToAttrs (
            map (
              e:
              lib.nameValuePair "lib-${e.name}-shellcheck" (
                pkgs.runCommand "shellcheck-${e.name}" { } ''
                  ${pkgs.shellcheck}/bin/shellcheck ${e.dir + "/lib.sh"}
                  touch $out
                ''
              )
            ) libEntries
          );

          sourceChecks = lib.listToAttrs (
            map (
              e:
              lib.nameValuePair "source-${e.name}-shellcheck" (
                pkgs.runCommand "shellcheck-source-${e.name}" { } ''
                  ${pkgs.shellcheck}/bin/shellcheck -s bash ${e.dir + "/source.sh"}
                  touch $out
                ''
              )
            ) sourceEntries
          );

          # Fixture stubs for the one leaf whose harness has to control the
          # external process its script runs: `start-agent`, which delegates the
          # whole launch to the stack app and so runs exactly one `nix`. They are
          # wired in at BUILD time only, into the harness's own variant of the
          # script (`mkTest`'s SCRIPT_UNDER_TEST); the shipped package keeps its
          # real dependency and reads no environment variable to pick an
          # executable, so nothing in a host environment can redirect it.
          #
          # `placeholders` maps a `${PKG_x}`/`${EXE_x}` placeholder name to the
          # package it resolves to instead of the nixpkgs attribute of that name.
          startAgentHarnessStubs = {
            placeholders = {
              nix = pkgs.writeShellApplication {
                name = "start-agent-test-nix";
                runtimeInputs = [ pkgs.coreutils ];
                text = ''
                  printf '%s\n' "$@" >> "''${STUB_NIX_ARGV:?}"
                  if [ -n "''${FAKE_NIX_STATUS:-}" ]; then
                    printf '%s\n' 'start-agent-test-nix: forced failure' >&2
                    exit "$FAKE_NIX_STATUS"
                  fi
                '';
              };
            };
          };

          # Same mechanism for `kubernetes-update-kubeconfig`, whose harness has
          # to drive two processes a build sandbox cannot: `nix` (evaluating
          # secrets.nix) and `age` (encrypting). Both are replaced at build time
          # only, in the harness's variant of the script.
          kubernetesUpdateKubeconfigHarnessStubs = {
            placeholders = {
              nix = pkgs.writeShellApplication {
                name = "kubernetes-update-kubeconfig-test-nix";
                text = ''
                  if [ -n "''${FAKE_NIX_STATUS:-}" ]; then
                    printf '%s\n' 'kubernetes-update-kubeconfig-test-nix: forced failure' >&2
                    exit "$FAKE_NIX_STATUS"
                  fi
                  printf '%s' "''${FAKE_NIX_JSON:-}"
                '';
              };
              age = pkgs.writeShellApplication {
                name = "kubernetes-update-kubeconfig-test-age";
                runtimeInputs = [ pkgs.coreutils ];
                text = ''
                  if [ -n "''${FAKE_AGE_STATUS:-}" ]; then
                    printf '%s\n' 'kubernetes-update-kubeconfig-test-age: forced failure' >&2
                    exit "$FAKE_AGE_STATUS"
                  fi
                  cat
                '';
              };
            };
          };

          # Per-leaf harness stubs; every other leaf has none, so its harness
          # exercises its own shipped package.
          harnessStubsFor =
            name:
            if name == "start-agent" then
              startAgentHarnessStubs
            else if name == "kubernetes-update-kubeconfig" then
              kubernetesUpdateKubeconfigHarnessStubs
            else
              { placeholders = { }; };

          # Optional per-leaf harness, for every leaf kind. A sibling test.sh is
          # both the opt-in marker (`hasTest` on the entry) and the harness
          # source: it is read verbatim (no implicit "./" rewrite -- a harness
          # points at fixtures through SCRIPT_SOURCE_DIR instead), assembled so
          # `#include` works, substituted so ${PKG_x}/${EXE_x} placeholders
          # work, and built with writeShellApplication for shellcheck coverage.
          # The result is only ever a check: leaves never depend on it (the
          # dependency direction is leaf package -> optional test -> the
          # checks.<system>.agent-validate aggregate, which skips the names in
          # `aggregateExcludedChecks`), and it never becomes a package, group,
          # overlay entry, or devShell.
          mkTest =
            e:
            let
              assembled = assembleScript {
                name = e.name;
                text = builtins.readFile (e.dir + "/test.sh");
              };
              substituted = substitutePackages {
                inherit pkgs;
                name = e.name;
                text = assembled;
              };
              harness = pkgs.writeShellApplication {
                name = "${e.name}-test";
                text = substituted.text;
                runtimeInputs = substituted.packages;
              };
              # Only runnable leaves have a package to hand the harness.
              isRunnable = builtins.elem e.kind [
                "shell"
                "go"
              ];
              stubs = harnessStubsFor e.name;
              # The build the harness exercises: its own package, unless it
              # needs an external process its script runs stubbed. Those stubs
              # are substituted into a separate build of the SAME assembled
              # text, so the harness still runs the real script.
              underTest =
                if !isRunnable then
                  ""
                else if builtins.attrNames stubs.placeholders == [ ] then
                  "${leaves.${e.name}}"
                else
                  "${pkgs.writeShellApplication {
                    # Same script name as the leaf, so the harness invokes the
                    # test build exactly the way it would invoke the shipped
                    # one (`bin/start-agent`).
                    name = e.name;
                    text =
                      (substitutePackages {
                        inherit pkgs;
                        name = e.name;
                        text = assembleScript {
                          name = e.name;
                          text = readDirScriptOfKind "run.sh" e.dir;
                        };
                        overrides = stubs.placeholders;
                      }).text;
                    runtimeInputs = [
                      pkgs.coreutils
                      pkgs.jq
                    ];
                  }}";
              args = {
                nativeBuildInputs = [ harness ];
                # The harness's documented entry points: where its leaf's
                # sources live (always set), the built leaf package and the
                # build it should actually run (both empty for lib/source
                # leaves, which have no package).
                SCRIPT_SOURCE_DIR = "${e.dir}";
                SCRIPT_PACKAGE = if isRunnable then "${leaves.${e.name}}" else "";
                SCRIPT_UNDER_TEST = underTest;
              };
            in
            pkgs.runCommand "${e.name}-test" args ''
              # A harness builds fixture trees, so it runs from a writable
              # working directory with a writable HOME/TMPDIR inside the build
              # sandbox, and must never need the network. $out is only touched
              # once the harness exited successfully.
              mkdir -p work/home work/tmp
              export HOME="$PWD/work/home"
              export TMPDIR="$PWD/work/tmp"
              cd "$HOME"
              ${harness}/bin/${e.name}-test
              touch $out
            '';

          testChecks = lib.listToAttrs (
            map (e: lib.nameValuePair "${e.name}-test" (mkTest e)) (lib.filter (e: e.hasTest) entries)
          );

          # One check per case of the exported assembler's own tests
          # (tests/assemble-script.nix). Each case is an eval-time assertion
          # wrapped in an empty derivation, so a wrong assembly fails
          # checks.<system>.agent-validate like any other check, and nothing
          # here needs the network, a fixture tree on disk outside the flake,
          # or a sub-process.
          mkAssembleScriptCheck =
            caseName:
            let
              case = assembleScriptTestCases.${caseName};
              attempt = builtins.tryEval case.actual;
              label = "assemble-script test '${caseName}'";
              name = "assemble-script-${caseName}";
            in
            if case.expectThrow or false then
              pkgs.runCommand name { } (
                assert lib.assertMsg (
                  !attempt.success
                ) "${label}: expected the call to throw, but it returned text";
                ''
                  touch $out
                ''
              )
            else
              pkgs.runCommand name { } (
                assert lib.assertMsg attempt.success "${label}: expected assembled text, but the call threw";
                assert lib.assertMsg (attempt.value == case.expect)
                  "${label}: assembled text differs\n--- expected ---\n${case.expect}\n--- actual ---\n${attempt.value}";
                ''
                  touch $out
                ''
              );

          assembleScriptChecks = lib.listToAttrs (
            map (caseName: lib.nameValuePair "assemble-script-${caseName}" (mkAssembleScriptCheck caseName)) (
              builtins.attrNames assembleScriptTestCases
            )
          );
        in
        assert checkGlobalUnique;
        {
          # Tests are checks only: they never appear in `packages`, a group
          # bundle, the overlay, or a devShell.
          inherit
            leaves
            libChecks
            sourceChecks
            testChecks
            assembleScriptChecks
            ;
          packages = leaves // groups;
        };

      interactiveShellInit = lib.concatMapStrings (
        e: (readDirScriptOfKind "source.sh" e.dir) + "\n"
      ) sourceEntries;

      # Cases for the exported `lib.assembleScript` interface. They are
      # evaluated through the flake output (`self.lib.assembleScript`), not the
      # let binding next to this one, so they double as the test that the
      # interface is usable from outside this flake.
      assembleScriptTestCases = import ./tests/assemble-script.nix {
        inherit lib;
        assembleScript = self.lib.assembleScript;
        scriptsDir = ./scripts;
        fixtures = ./tests/fixtures;
      };
    in
    flake-utils.lib.eachSystem
      (builtins.filter (s: s != "x86_64-darwin") flake-utils.lib.defaultSystems)
      (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          built = mkScripts pkgs;
          # Built from the individual scripts only, so group bundles don't
          # link every binary a second time.
          all = pkgs.symlinkJoin {
            name = "scripts-all";
            paths = builtins.attrValues built.leaves;
          };

          # Every individual leaf package, every lib/source shellcheck, every
          # optional test harness, and every exported-assembler test case.
          # Group bundles (symlinkJoins) are intentionally excluded, and
          # `baseChecks` is where the original agent-validate *package* stays
          # under its own name.
          baseChecks =
            built.leaves
            // built.libChecks
            // built.sourceChecks
            // built.testChecks
            // built.assembleScriptChecks;

          # Test harnesses that wait on operational timeouts, so they are kept
          # out of the agent-validate aggregate. They stay exported as
          # `checks.<system>.<name>` for explicit runs.
          aggregateExcludedChecks = [
            "backup-stack-tests-test"
          ];

          aggregateInputs = removeAttrs baseChecks aggregateExcludedChecks;

          # The flake's own checks.<system>.agent-validate aggregate: an empty
          # marker whose real work is building every check in `aggregateInputs`
          # via buildInputs, so `nix build .#checks.<system>.agent-validate`
          # covers the whole flake (this is the contract agent-validate
          # preflights before building it for a flake-owned change).
          #
          # That ATTRIBUTE name is fixed by the contract and must stay
          # `agent-validate`. The derivation it points at is deliberately named
          # `aggregate-check` instead, so it is never confused with the
          # `agent-validate` SCRIPT package that also lives in `baseChecks` via
          # `leaves` and is built as a dependency here -- naming the derivation
          # `agent-validate` too is exactly what creates that confusion (and
          # what makes `nix flake show` look self-referential). See
          # nix/agentic-ai-stack/flake.nix for the same convention.
          aggregateCheck =
            pkgs.runCommand "aggregate-check"
              {
                buildInputs = builtins.attrValues aggregateInputs;
              }
              ''
                touch $out
              '';
        in
        {
          packages = built.packages // {
            inherit all;
            default = all;
          };

          # Group bundles (symlinkJoins) are intentionally excluded here --
          # only individual packages, lib/source shellcheck checks, optional
          # test harnesses, exported-assembler test cases, and the aggregate
          # run. Every harness is exported here, including the ones the
          # aggregate skips.
          checks = baseChecks // {
            agent-validate = aggregateCheck;
          };

          devShells = builtins.mapAttrs (_: pkg: pkgs.mkShell { packages = [ pkg ]; }) built.packages // {
            default = pkgs.mkShell {
              packages = [
                pkgs.go
                pkgs.shellcheck
                pkgs.nix-update
              ]
              ++ builtins.attrValues built.leaves;
            };
          };
        }
      )
    // {
      inherit interactiveShellInit;

      # Public interface for other flakes (see README.md, "Assembling script
      # text from another flake"): `lib.assembleScript` resolves `#include`
      # directives against this flake's libs, plus an optional custom library
      # directory. System-independent -- it only reads text.
      lib = {
        inherit assembleScript;
      };

      overlays.default = final: _prev: {
        # Nested under `ahilt-scripts` to avoid shadowing real nixpkgs names.
        # `all` is deliberately left out here; it's a packaging convenience,
        # not something that belongs in the global package set.
        ahilt-scripts = (mkScripts final).packages;
      };
    };
}
