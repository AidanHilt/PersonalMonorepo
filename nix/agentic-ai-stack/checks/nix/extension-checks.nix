{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  picrophone-lockfile =
    pkgs.runCommand "picrophone-lockfile-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.jq
        ];
      }
      ''
        set -eu
        lock=${../../extensions/package-lock.json}
        manifest=${../../extensions/package.json}
        update_script=${../../scripts/update-pi-extensions.sh}
        key="node_modules/picrophone/node_modules/picrophone-win32"

        fail() {
          echo "picrophone-lockfile-check FAIL: $*" >&2
          exit 1
        }

        jq empty "$lock" || fail "extensions/package-lock.json is not valid JSON"

        want="$(jq -r '.dependencies.picrophone // "<missing>"' "$manifest")"
        [ "$want" != "<missing>" ] ||
          fail "extensions/package.json does not declare picrophone"

        got_root="$(jq -r '.packages[""].dependencies.picrophone // "<missing>"' "$lock")"
        [ "$got_root" = "$want" ] ||
          fail "lockfile root dependency for picrophone is '$got_root', package.json says '$want'"
        got_pkg="$(jq -r '.packages["node_modules/picrophone"].version // "<missing>"' "$lock")"
        [ "$got_pkg" = "$want" ] ||
          fail "lockfile picrophone entry is '$got_pkg', package.json says '$want'"

        jq -e --arg k "$key" --arg v "$want" \
          '.packages[$k] | .optional == true and .version == $v' "$lock" >/dev/null ||
          fail "missing optional placeholder entry $key at version $want"
        jq -e --arg k "$key" \
          '.packages[$k] | (has("resolved") or has("integrity")) | not' "$lock" >/dev/null ||
          fail "placeholder $key carries resolved/integrity"

        jq -e '.packages["node_modules/picrophone-darwin"] | .optional == true and (.os == ["darwin"])' "$lock" >/dev/null ||
          fail "node_modules/picrophone-darwin is not an os-gated optional dependency"

        grep -Fq "$key" "$update_script" ||
          fail "scripts/update-pi-extensions.sh no longer re-adds $key after lockfile regeneration"

        touch $out
      '';

  picrophone-platform-gating =
    assert pkgs.lib.assertMsg
      (builtins.elem "picrophone" self.packages.${system}.pi-extra-extensions.linuxOmittedExtensions)
      "extra-extensions.nix: picrophone must stay in linuxOmittedExtensions (no Linux voice implementation)";
    assert pkgs.lib.assertMsg
      (builtins.elem "picrophone-darwin" self.packages.${system}.pi-extra-extensions.trimImmuneDirs)
      "extra-extensions.nix: picrophone-darwin must stay in trimImmuneDirs (code-signed Picrophone.app)";
    pkgs.runCommand "picrophone-platform-gating-check" { } ''
      touch $out
    '';

  extension-runtime-libraries =
    let
      bundle = self.packages.${system}.pi-extra-extensions;
      manifest = builtins.fromJSON (builtins.readFile ../../extensions/package.json);
      dependencies = manifest.dependencies or { };
      libraries = bundle.runtimeLibraryDeps;
      undeclared = pkgs.lib.filter (name: !(dependencies ? ${name})) libraries;
      discovered = pkgs.lib.filter (
        name:
        pkgs.lib.any (fragment: pkgs.lib.hasPrefix "npm:${name}@" fragment) bundle.packagesListFragment
      ) libraries;
    in
    assert pkgs.lib.assertMsg (libraries != [ ])
      "extra-extensions.nix: runtimeLibraryDeps must name the dependencies extensions import as libraries (yaml today) rather than leaving the list empty";
    assert pkgs.lib.assertMsg (undeclared == [ ])
      "extra-extensions.nix: runtimeLibraryDeps names dependency(ies) package.json does not declare: ${pkgs.lib.concatStringsSep ", " undeclared}";
    assert pkgs.lib.assertMsg (discovered == [ ])
      "extra-extensions.nix: a runtime library must not appear in packagesListFragment, or pi tries to load it as a package: ${pkgs.lib.concatStringsSep ", " discovered}";
    pkgs.runCommand "extension-runtime-libraries-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
        ];
        inherit libraries;
      }
      ''
        set -eu
        bundle=${bundle}

        fail() {
          echo "extension-runtime-libraries-check FAIL: $*" >&2
          exit 1
        }

        for name in $libraries; do
          [ -f "$bundle/node_modules/$name/package.json" ] ||
            fail "the bundle's shared node_modules has no $name, so an extension importing it cannot resolve it"
          [ ! -e "$bundle/$name" ] ||
            fail "$name is surfaced flat in the bundle, so pi would discover it as an extension"
        done

        touch $out
      '';

  extension-bundle-modes =
    pkgs.runCommand "extension-bundle-modes-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gawk
          pkgs.gnugrep
        ];
        bundle = self.packages.${system}.pi-extra-extensions;
        isDarwin = if pkgs.stdenv.hostPlatform.isDarwin then "1" else "0";
      }
      ''
        set -eu

        fail() {
          echo "extension-bundle-modes-check FAIL: $*" >&2
          exit 1
        }

        launcher=${
          pkgs.writeText "start-agent-assembled.sh" (
            self.inputs.scripts.lib.assembleScript {
              name = "start-agent";
              text = builtins.readFile ../../scripts/start-agent.sh;
              customLibraryDir = ../../scripts/libs;
            }
          )
        }

        seeded="$(grep -Fc 'seed_bundle_as_pi "' "$launcher" || true)"
        [ "$seeded" = 2 ] ||
          fail "start-agent.sh seeds $seeded bundle(s) through seed_bundle_as_pi, expected 2 (extensions and skills)"
        if grep -Fq -- '--no-preserve=mode' "$launcher"; then
          fail "start-agent.sh still copies with --no-preserve=mode, which drops the store's exec bits"
        fi

        helper="$bundle/node_modules/picrophone-darwin/bin/picrophone"
        app="$bundle/node_modules/picrophone-darwin/bin/Picrophone.app/Contents/MacOS/Picrophone"
        if [ "$isDarwin" = 1 ]; then
          for bin in "$helper" "$app"; do
            [ -f "$bin" ] || fail "the built bundle is missing $bin"
            [ -x "$bin" ] ||
              fail "not executable in the built bundle: $bin (mode $(stat -c '%a' "$bin"))"
          done
        fi

        work="$PWD/work"
        mkdir -p "$work/src/bin/Picrophone.app/Contents/MacOS" "$work/dest/bin"
        printf 'helper\n' > "$work/src/bin/picrophone"
        printf 'app\n' > "$work/src/bin/Picrophone.app/Contents/MacOS/Picrophone"
        printf '{}\n' > "$work/src/package.json"
        printf 'stale\n' > "$work/dest/bin/picrophone"
        chmod 0555 "$work/src/bin" "$work/src/bin/Picrophone.app/Contents/MacOS"
        chmod 0555 "$work/src/bin/picrophone" "$work/src/bin/Picrophone.app/Contents/MacOS/Picrophone"
        chmod 0444 "$work/src/package.json"
        chmod 0644 "$work/dest/bin/picrophone"

        awk '/^seed_bundle_as_pi/ { infn = 1 } infn { print } infn && /^}/ { exit }' "$launcher" > "$work/seed_fn.sh"
        grep -Fq -- 'cp -R --preserve=mode' "$work/seed_fn.sh" ||
          fail "start-agent.sh's seed_bundle_as_pi no longer copies with --preserve=mode"
        grep -Fq -- 'chmod -R u+w' "$work/seed_fn.sh" ||
          fail "start-agent.sh's seed_bundle_as_pi no longer restores owner write on the copy"
        sudo() {
          while [ "$#" -gt 0 ] && [ "$1" = "-u" ]; do shift 2; done
          "$@"
        }
        . "$work/seed_fn.sh"

        seed_bundle_as_pi "$work/src" "$work/dest" ||
          fail "seed_bundle_as_pi failed"

        [ "$(cat "$work/dest/bin/picrophone")" = helper ] ||
          fail "seeding did not replace an existing destination file's contents"
        for f in "$work/dest/bin/picrophone" "$work/dest/bin/Picrophone.app/Contents/MacOS/Picrophone" \
          "$work/dest/bin" "$work/dest/bin/Picrophone.app/Contents/MacOS"; do
          [ -x "$f" ] || fail "not executable after seeding: $f (mode $(stat -c '%a' "$f"))"
          [ -w "$f" ] || fail "not owner-writable after seeding, so the next launch cannot reseed: $f"
        done
        [ -x "$work/dest/bin/picrophone" ] ||
          fail "reseeding did not restore the exec bit on a destination file that had lost it"

        seed_bundle_as_pi "$work/src" "$work/dest" ||
          fail "a second seeding run over an existing destination failed"
        [ -x "$work/dest/bin/picrophone" ] ||
          fail "a second seeding run lost the exec bit"

        [ "$(stat -c '%a' "$work/src/bin/picrophone")" = 555 ] ||
          fail "seeding changed the source tree's modes"

        touch $out
      '';
}
