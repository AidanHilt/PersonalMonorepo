# The pinned extension bundle: lockfile special case, platform gating, and the
# exec bits across the store-to-agent-dir trip.

{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  # picrophone's win32 placeholder (extensions/README.md): 0.10.3 declares
  # an optional dependency that was never published, so the lockfile carries
  # a placeholder `npm ci` accepts and regeneration has to put it back.
  # Regenerating for real needs npm and the registry, so the re-add side is
  # pinned by asserting the update script still contains it.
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

        # The declared version, the root lock entry and the resolved package
        # entry have to agree, or `npm ci` sees a stale tree.
        got_root="$(jq -r '.packages[""].dependencies.picrophone // "<missing>"' "$lock")"
        [ "$got_root" = "$want" ] ||
          fail "lockfile root dependency for picrophone is '$got_root', package.json says '$want'"
        got_pkg="$(jq -r '.packages["node_modules/picrophone"].version // "<missing>"' "$lock")"
        [ "$got_pkg" = "$want" ] ||
          fail "lockfile picrophone entry is '$got_pkg', package.json says '$want'"

        # picrophone-win32 is optional but was never published: the placeholder
        # must exist, be optional, carry the same version, and resolve/verify
        # nothing -- a resolved or integrity field would send npm after a 404.
        jq -e --arg k "$key" --arg v "$want" \
          '.packages[$k] | .optional == true and .version == $v' "$lock" >/dev/null ||
          fail "missing optional placeholder entry $key at version $want"
        jq -e --arg k "$key" \
          '.packages[$k] | (has("resolved") or has("integrity")) | not' "$lock" >/dev/null ||
          fail "placeholder $key carries resolved/integrity"

        # picrophone-darwin is an ordinary os-gated optional dependency.
        jq -e '.packages["node_modules/picrophone-darwin"] | .optional == true and (.os == ["darwin"])' "$lock" >/dev/null ||
          fail "node_modules/picrophone-darwin is not an os-gated optional dependency"

        # Regeneration drops the placeholder, so the update script re-adds it.
        grep -Fq "$key" "$update_script" ||
          fail "scripts/update-pi-extensions.sh no longer re-adds $key after lockfile regeneration"

        touch $out
      '';

  # The two name-keyed gates that keep picrophone honest: dropping either
  # regresses silently (Linux would discover a /voice that cannot record, or
  # the .d.ts trim would de-sign Picrophone.app). Asserted at eval time
  # because a Linux bundle cannot be built on Darwin.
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

  # The picrophone helper and Picrophone.app's binary have to be
  # EXECUTABLE at both ends of their trip: in the built bundle (where Nix
  # normalizes modes) and in the pi-owned agent dir the launcher reseeds.
  # The seeding half runs the launcher's own seed_bundle_as_pi against a
  # store-like source and a destination that already lost the exec bit; the
  # built bundle's own modes are only asserted on Darwin.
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

        # 1. Both bundles are seeded through the mode-preserving function,
        #    and nothing copies with --no-preserve=mode again.
        seeded="$(grep -Fc 'seed_bundle_as_pi "' "$launcher" || true)"
        [ "$seeded" = 2 ] ||
          fail "start-agent.sh seeds $seeded bundle(s) through seed_bundle_as_pi, expected 2 (extensions and skills)"
        if grep -Fq -- '--no-preserve=mode' "$launcher"; then
          fail "start-agent.sh still copies with --no-preserve=mode, which drops the store's exec bits"
        fi

        # 2. The built bundle ships both binaries executable.
        helper="$bundle/node_modules/picrophone-darwin/bin/picrophone"
        app="$bundle/node_modules/picrophone-darwin/bin/Picrophone.app/Contents/MacOS/Picrophone"
        if [ "$isDarwin" = 1 ]; then
          for bin in "$helper" "$app"; do
            [ -f "$bin" ] || fail "the built bundle is missing $bin"
            [ -x "$bin" ] ||
              fail "not executable in the built bundle: $bin (mode $(stat -c '%a' "$bin"))"
          done
        fi

        # 3. Seeding: a read-only store-like source over a destination an
        #    earlier mode-dropping copy already flattened.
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

        # The real function body, run with `sudo -u pi` reduced to the
        # command itself (the build user owns every path here).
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

        # 4. A second seed over the freshly seeded tree is idempotent.
        seed_bundle_as_pi "$work/src" "$work/dest" ||
          fail "a second seeding run over an existing destination failed"
        [ -x "$work/dest/bin/picrophone" ] ||
          fail "a second seeding run lost the exec bit"

        # 5. The read-only source is never rewritten.
        [ "$(stat -c '%a' "$work/src/bin/picrophone")" = 555 ] ||
          fail "seeding changed the source tree's modes"

        touch $out
      '';
}
