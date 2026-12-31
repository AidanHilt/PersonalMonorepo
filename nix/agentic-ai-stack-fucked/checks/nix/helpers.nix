# The host-side Go helpers under helpers/: flake.nix's directory discovery, and
# the launcher's fd/log discipline for the helpers it starts (foreground,
# --detached and shell).

{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

let
  helpersDir = ../../helpers;
  # The BUILD-TIME assembled text (see flake.nix's mkStackApp): the checkout
  # copies carry `#include` directives, so the launcher's fd/log discipline and
  # its generated wrapper only exist once assembled.
  assemble =
    name: script:
    self.inputs.scripts.lib.assembleScript {
      inherit name;
      text = builtins.readFile script;
      customLibraryDir = ../../scripts/libs;
    };
  launcherSrc = ../../scripts/start-agent.sh;
  shellSrc = ../../scripts/shell.sh;
  launcher = pkgs.writeText "start-agent-assembled.sh" (assemble "start-agent" launcherSrc);
  shellScript = pkgs.writeText "shell-assembled.sh" (assemble "shell" shellSrc);
  # The one library that starts the approval helper.
  commonLib = ../../scripts/libs/session/lib.sh;
  libsDir = ../../scripts/libs;
  flakeFile = ../../flake.nix;
  packageChecks = ./package-checks.nix;
  approvalMain = ../../helpers/approval-helper/main.go;

  # flake.nix's own selection rule, recomputed: every directory under helpers/
  # is a helper module, sorted so the package set never depends on the
  # filesystem.
  helperEntries = builtins.readDir helpersDir;
  discoveredNames = builtins.sort builtins.lessThan (
    builtins.attrNames (pkgs.lib.filterAttrs (_name: type: type == "directory") helperEntries)
  );
  missingModules = builtins.filter (
    name: !(builtins.pathExists (helpersDir + "/${name}/go.mod"))
  ) discoveredNames;
in
{
  helpers =
    pkgs.runCommand "helpers-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
        ];
        discovered = pkgs.lib.concatStringsSep " " discoveredNames;
        missing = pkgs.lib.concatStringsSep " " missingModules;
        approvalHelper = self.packages.${system}.approval-helper;
        voiceHelper = self.packages.${system}.voice-launch-helper;
      }
      ''
        set -eu

        fail() {
          echo "helpers-check FAIL: $*" >&2
          exit 1
        }

        helpers=${helpersDir}
        launcher=${launcher}
        launcher_src=${launcherSrc}
        shell_sh=${shellScript}
        shell_src=${shellSrc}
        common_sh=${commonLib}
        libs=${libsDir}
        flake=${flakeFile}
        package_checks=${packageChecks}
        approval_main=${approvalMain}

        # --- directory discovery ----------------------------------------------
        # Every directory under helpers/ is a Go module, so discovery can never
        # silently skip one. Add a name here when adding a helper.
        [ -z "$missing" ] ||
          fail "helpers/ carries $missing without a go.mod -- every directory there must be a Go helper module (flake.nix rejects it at evaluation time)"
        expected="approval-helper voice-launch-helper"
        [ "$discovered" = "$expected" ] ||
          fail "helpers/ discovery yields '$discovered', expected '$expected' (directories: $(ls -1 "$helpers" | tr '\n' ' '))"

        # A discovered helper's package builds, and its binary is named after its
        # directory: discovery feeds one build interface, so the two cannot
        # drift apart.
        for pair in "$approvalHelper:approval-helper" "$voiceHelper:voice-launch-helper"; do
          drv="''${pair%%:*}"
          bin="''${pair#*:}"
          [ -x "$drv/bin/$bin" ] ||
            fail "the discovered helper '$bin' does not build $drv/bin/$bin"
        done

        # The build interface is generic: names and src paths come from the
        # directory listing, not from a per-helper stanza.
        for needle in \
          'builtins.readDir ./helpers' \
          'builtins.sort builtins.lessThan' \
          'pname = name;' \
          'helperPackages = pkgs.lib.genAttrs helperNames mkHelper;' \
          '// helperPackages;'
        do
          grep -Fq "$needle" "$flake" ||
            fail "flake.nix no longer discovers helpers through the shared build interface ('$needle' absent)"
        done
        if grep -Eq 'src = \./(approval-helper|voice-launch-helper)' "$flake"; then
          fail "flake.nix still builds a helper from a hardcoded path instead of helpers/"
        fi
        grep -Fq 'is not a Go helper module' "$flake" ||
          fail "flake.nix no longer rejects a malformed directory under helpers/ with an actionable error"

        # The two tested packages stay in the aggregate, so their `go test ./...`
        # coverage cannot be dropped silently. The attribute path is matched
        # through bracket expressions, so bash never expands it.
        for package in approval-helper voice-launch-helper; do
          grep -Eq "packages[.][$][{]system[}][.]$package;" "$package_checks" ||
            fail "checks/nix/package-checks.nix no longer names the $package package, dropping its tests from the aggregate"
        done

        # --- one launch path for the approval helper --------------------------
        # The helper prints its startup JSON -- bearer token included -- to
        # stdout, so exactly one place may start it, and that place discards fd 1
        # and logs only fd 2.
        grep -Fq '"$APPROVAL_HELPER_BIN" --ui auto --info-file "$info_file"' "$common_sh" ||
          fail "the session library no longer starts the approval helper through one interface"
        grep -Fq '>/dev/null 2>>"$log_file" &' "$common_sh" ||
          fail "the session library no longer discards the approval helper's stdout while logging its stderr"
        helper_starts="$(grep -R -h -F '"$APPROVAL_HELPER_BIN" --ui auto' "$libs" "$launcher_src" "$shell_src" | wc -l)"
        [ "$helper_starts" -eq 1 ] ||
          fail "the approval helper is started directly in $helper_starts place(s) instead of only through the session library's start_approval_helper"
        for script in "$launcher" "$shell_sh" "$common_sh"; do
          if grep -Eq 'APPROVAL_HELPER_BIN.*\|' "$script"; then
            fail "$(basename "$script") pipes the approval helper's output somewhere"
          fi
          if grep -Eq 'APPROVAL_HELPER_BIN.*2>&1' "$script"; then
            fail "$(basename "$script") merges the approval helper's stdout into its diagnostics log"
          fi
          if grep -Eq 'rm .*HELPER_LOG' "$script"; then
            fail "$(basename "$script") deletes the helper log, losing a failed launch's diagnostics"
          fi
          if grep -Eq 'HELPER_LOG=.*RUN_DIR' "$script"; then
            fail "$(basename "$script") writes the helper log into the pi-owned run dir, which the invoking user cannot write"
          fi
        done
        # The token really does reach stdout in the helper itself, which is why
        # the fd-1 discard above is load-bearing; --info-file stays 0600.
        grep -Fq 'fmt.Fprintln(stdout, string(startupLine))' "$approval_main" ||
          fail "the approval helper no longer documents its token on stdout -- re-check the launcher's fd-1 handling"
        grep -Fq '0o600' "$approval_main" ||
          fail "the approval helper no longer writes its --info-file mode 0600"

        # --- log files are per-launch, private, and reported ------------------
        grep -Fq 'mktemp "''${TMPDIR:-/tmp}/pi-sandbox-helper-$session_name.XXXXXX"' "$common_sh" ||
          fail "helper_log_path no longer creates a unique (concurrent sessions), invoking-user-owned (mode 0600) log per launch"
        for script in "$launcher" "$shell_sh"; do
          grep -Fq 'Approval helper diagnostics: $HELPER_LOG' "$script" ||
            fail "$(basename "$script") no longer reports where the approval helper's diagnostics land"
          grep -Fq 'helper log:' "$script" ||
            fail "$(basename "$script") --dry-run no longer reports the helper log location"
        done

        # --- all three launch modes ------------------------------------------
        # 1. Foreground: the helper start sits inside the foreground branch.
        fg_line="$(grep -n -F 'if [ "$DETACHED_FLAG" != "1" ]; then' "$launcher" | cut -d: -f1)"
        start_helper_line="$(grep -n -F 'start_approval_helper "$INFO_FILE" "$HELPER_LOG"' "$launcher" | cut -d: -f1)"
        detached_line="$(grep -n -F 'sudo -v' "$launcher" | cut -d: -f1)"
        [ -n "$fg_line" ] && [ -n "$start_helper_line" ] && [ -n "$detached_line" ] ||
          fail "start-agent.sh no longer has a foreground branch that starts the approval helper"
        [ "$start_helper_line" -gt "$fg_line" ] && [ "$start_helper_line" -lt "$detached_line" ] ||
          fail "the foreground approval helper is no longer started inside the foreground branch"

        # 2. --detached: the generated wrapper starts it through the same
        #    interface, so its stdout can never land in $WRAPPER_LOG (which
        #    collects the wrapper's own output with 2>&1).
        wrapper_open="$(grep -n -F 'cat >"$wrapper_script" <<WRAPPER' "$launcher" | cut -d: -f1)"
        wrapper_helper="$(grep -n -F 'start_approval_helper "$HELPER_INFO_FILE" "$HELPER_LOG"' "$launcher" | cut -d: -f1)"
        wrapper_close="$(grep -n -x -F 'WRAPPER' "$launcher" | tail -1 | cut -d: -f1)"
        [ -n "$wrapper_open" ] && [ -n "$wrapper_helper" ] && [ -n "$wrapper_close" ] ||
          fail "the --detached wrapper no longer starts the approval helper through start_approval_helper"
        [ "$wrapper_helper" -gt "$wrapper_open" ] && [ "$wrapper_helper" -lt "$wrapper_close" ] ||
          fail "the --detached wrapper's helper start is outside the generated wrapper script"

        # 3. Shell: the same interface, one call.
        shell_helper_calls="$(grep -c -F 'start_approval_helper "' "$shell_sh" || true)"
        [ "$shell_helper_calls" = "1" ] ||
          fail "shell.sh no longer starts its own approval helper through the session library's interface ($shell_helper_calls calls)"

        # The voice launch helper is kept off the TUI too, and off its own log's
        # stdout position, while its diagnostics join the same per-launch log.
        grep -Fq '>/dev/null 2>>"$HELPER_LOG" &' "$launcher" ||
          fail "start-agent.sh no longer redirects the voice launch helper away from the foreground TUI"

        # --- startup failures are actionable ---------------------------------
        for script in "$launcher" "$shell_sh"; do
          for needle in \
            'exited before writing its startup info file -- see $HELPER_LOG' \
            'never wrote its startup info file -- check $HELPER_LOG'
          do
            grep -Fq "$needle" "$script" ||
              fail "$(basename "$script") does not name the helper log when the approval helper fails to start ('$needle' absent)"
          done
          # Every one of those messages is followed by a non-zero exit, so a
          # failed startup can never be mistaken for a live session.
          awk '/startup info file/ {
                 ok = 0
                 for (i = 0; i < 3; i++) {
                   if ((getline line) <= 0) break
                   if (line ~ /exit 1/) ok = 1
                 }
                 if (!ok) {
                   printf "%s: startup-failure message without a non-zero exit: %s\n", FILENAME, $0
                   bad = 1
                 }
               }
               END { exit bad }' "$script" ||
            fail "$(basename "$script") reports a helper startup failure without exiting non-zero"
          grep -Fq 'set -euo pipefail' "$script" ||
            fail "$(basename "$script") no longer runs under set -euo pipefail"
        done

        # --- no token on a command line or in a log --------------------------
        for script in "$launcher" "$shell_sh" "$common_sh"; do
          if grep -Fq -- '--token' "$script"; then
            fail "$(basename "$script") puts a token on a command line"
          fi
        done
        if grep -Eq 'INFO_FILE.*>>?"\$(HELPER_LOG|WRAPPER_LOG)' "$launcher" "$shell_sh"; then
          fail "a launcher writes the helper's info file (which holds the bearer token) into a log"
        fi

        touch $out
      '';
}
