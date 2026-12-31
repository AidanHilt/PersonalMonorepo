# The persona hierarchy: discovery, validation, derivation, runtime settings.
#
# work-profile/dm-profile pin what each persona's RESOLVED nono profile is;
# profile-inheritance pins the shared-base split. Neither says anything about
# how a persona is FOUND or what its runtime settings prepare. This check does:
# it drives the personas library against a fixture hierarchy (discovery,
# name/path validation, agent-dir derivation, the runtime settings file and its
# defaults), and pins the launcher/shell wiring that consumes those settings.
# `persona-launch-mapping` (checks/nix/persona-launch-mapping.nix) owns the
# `--profile` mapping end to end through the real launcher's --dry-run.

{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

let
  # The launcher's BUILD-TIME assembled text: the checkout copy carries
  # `#include` directives, so it is not runnable on its own (see flake.nix's
  # mkStackApp), and the wiring pinned below is only visible once they are
  # resolved.
  assemble =
    name: script:
    self.inputs.scripts.lib.assembleScript {
      inherit name;
      text = builtins.readFile script;
      customLibraryDir = ../../scripts/libs;
    };
  launcherText = pkgs.writeText "start-agent-assembled.sh" (
    assemble "start-agent" ../../scripts/start-agent.sh
  );
  shellText = pkgs.writeText "shell-assembled.sh" (assemble "shell" ../../scripts/shell.sh);
  libCommon = ../../scripts/lib-common.sh;
  libs = ../../scripts/libs;
in
{
  # Discovery and validation, against a fixture hierarchy whose root is the stack
  # instance's personas/ directory -- a tree laid out here under a name of this
  # check's own choosing. Every case that must be REFUSED is a case that could
  # otherwise silently change which persona a launch resolves to.
  persona-discovery =
    pkgs.runCommand "persona-discovery-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gawk
          pkgs.gnugrep
          pkgs.jq
        ];
        launcher = launcherText;
        shell = shellText;
        inherit libCommon libs;
        # The REAL persona tree, read at build time: every shipped persona's
        # settings are pinned through these files, so they have to be present
        # (the assertions that read them are unconditional).
        personasTree = ../../personas;
        workPermissionConfig = ../../personas/work/agent/extensions/pi-permission-system/config.json;
        dmPermissionConfig = ../../personas/dm/agent/extensions/pi-permission-system/config.json;
      }
      ''
        set -eu

        fail() {
          echo "persona-discovery-check FAIL: $*" >&2
          exit 1
        }

        expect() { # expect LABEL WANT ACTUAL
          [ "$3" = "$2" ] || fail "$1: got '$3', expected '$2'"
        }

        work="$PWD/work"
        stack="$work/stack-copy"
        personas="$stack/personas"
        mkdir -p "$personas/shared" "$personas/work/agent" "$personas/dm/agent" "$stack/scripts"
        # The library is sourced from a laid-out scripts tree: lib-common.sh
        # resolves its includes relative to its OWN directory, so the store copy
        # of it (a bare file) cannot find libs/.
        cp "$libCommon" "$stack/scripts/lib-common.sh"
        cp -R "$libs" "$stack/scripts/libs"
        printf '{}\n' > "$personas/shared/common.base.json"
        printf '{}\n' > "$personas/shared/web-search.json"
        for persona in work dm; do
          printf '{}\n' > "$personas/$persona/profile.base.json"
        done
        # A top-level FILE is not a persona (this directory's own README.md).
        printf '# personas\n' > "$personas/README.md"

        export PERSONAL_MONOREPO_LOCATION="$work/mono"
        . "$stack/scripts/lib-common.sh"

        # 1. Discovery is a directory listing. The reserved shared directory and
        #    a ".*" scratch directory are not personas, and a plain file is not
        #    either.
        mkdir -p "$personas/.scratch/agent"
        expect "discovered personas" "$(printf 'dm\nwork')" "$(persona_discover)"
        if persona_discover | grep -q -x -e "$PERSONA_SHARED_NAME" -e .scratch; then
          fail "persona_discover enumerated the reserved shared directory or a .* scratch directory"
        fi
        rmdir "$personas/.scratch/agent" "$personas/.scratch"

        # 2. Paths are DERIVED from the persona name, not listed: a persona
        #    directory's own two entries, the reserved directory's shared
        #    ones, and the persona's runtime settings file. COMMON_PROFILE comes
        #    from ONE place, so the launch-time copy and the `extends` name every
        #    persona carries cannot drift apart.
        expect "work profile" "$personas/work/profile.base.json" "$(persona_profile_for work)"
        expect "dm profile" "$personas/dm/profile.base.json" "$(persona_profile_for dm)"
        expect "work config tree" "$personas/work/agent" "$(persona_config_dir_for work)"
        expect "dm config tree" "$personas/dm/agent" "$(persona_config_dir_for dm)"
        expect "work runtime settings" "$personas/work/runtime.json" "$(persona_runtime_file_for work)"
        expect "shared nono base" "$personas/shared/common.base.json" "$COMMON_PROFILE"
        expect "shared web-search config" "$personas/shared/web-search.json" "$CONFIG_WEB_SEARCH"
        expect "shared base name" "pi-sandbox-common" "$COMMON_PROFILE_NAME"

        # 3. The agent dir is derived UNIFORMLY from the persona name -- no
        #    persona name is special-cased and no legacy path is aliased -- so
        #    work, dm and a new persona all get agent-<name>.
        expect "work agent dir" "/var/lib/pi/.pi/agent-work" "$(agent_dir_for work)"
        expect "dm agent dir" "/var/lib/pi/.pi/agent-dm" "$(agent_dir_for dm)"

        # 4. Runtime settings: an absent file means the documented minimal
        #    defaults, and every field of a present one resolves on its own.
        expect "default gitIdentity" "optional" "$(persona_runtime_field work gitIdentity)"
        expect "default go" "false" "$(persona_runtime_field work go)"
        expect "default mediatedNix" "false" "$(persona_runtime_field work mediatedNix)"
        expect "default auth" "shared" "$(persona_runtime_field work auth)"
        persona_git_identity_required work &&
          fail "an absent runtime.json required a git author identity"
        persona_go_enabled work && fail "an absent runtime.json enabled the Go toolchain"
        persona_mediated_nix_enabled work &&
          fail "an absent runtime.json enabled the mediated nix scratch HOME"
        expect "default auth mode" "shared" "$(persona_auth_mode work)"
        expect "absent settings are valid" "" "$(persona_runtime_problem work)"
        persona_require_launchable work || fail "a persona with no runtime.json is not launchable"

        #    Every feature, one at a time and then all together.
        printf '{\n  "gitIdentity": "required",\n  "go": true,\n  "mediatedNix": true,\n  "auth": "local"\n}\n' \
          > "$personas/dm/runtime.json"
        expect "declared gitIdentity" "required" "$(persona_runtime_field dm gitIdentity)"
        expect "declared go" "true" "$(persona_runtime_field dm go)"
        expect "declared mediatedNix" "true" "$(persona_runtime_field dm mediatedNix)"
        expect "declared auth" "local" "$(persona_auth_mode dm)"
        persona_git_identity_required dm || fail "a declared required gitIdentity was demoted"
        persona_go_enabled dm || fail "a declared go setting was ignored"
        persona_mediated_nix_enabled dm || fail "a declared mediatedNix setting was ignored"
        persona_require_launchable dm || fail "a persona with valid runtime.json is not launchable"

        #    A partial file keeps the defaults for the fields it omits.
        printf '{ "go": true }\n' > "$personas/dm/runtime.json"
        expect "partial file keeps the gitIdentity default" "optional" \
          "$(persona_runtime_field dm gitIdentity)"
        expect "partial file keeps the auth default" "shared" "$(persona_auth_mode dm)"
        expect "partial file keeps go" "true" "$(persona_runtime_field dm go)"

        #    Absent settings file, unusable settings files: every failure mode
        #    is refused BEFORE any state is created, naming the persona.
        rm -f "$personas/dm/runtime.json"
        for bad in \
          'not-json' \
          '[]' \
          '{"gitIdentity":"sometimes"}' \
          '{"gitIdentity":true}' \
          '{"go":"yes"}' \
          '{"mediatedNix":1}' \
          '{"auth":"kerberos"}' \
          '{"auth":null}' \
          '{"go":true,"wat":1}'; do
          printf '%s\n' "$bad" > "$personas/dm/runtime.json"
          set +e
          output="$(persona_require_launchable dm 2>&1)"
          status=$?
          set -e
          [ "$status" -ne 0 ] || fail "persona_require_launchable accepted unusable runtime settings: $bad"
          case "$output" in
          *"dm"*"runtime settings"*) ;;
          *) fail "the refusal of '$bad' does not name the persona and its runtime settings: $output" ;;
          esac
        done

        #    A symlinked or non-regular settings file is never followed.
        rm -f "$personas/dm/runtime.json"
        printf '{ "go": true }\n' > "$work/real-runtime.json"
        ln -s "$work/real-runtime.json" "$personas/dm/runtime.json"
        set +e
        output="$(persona_require_launchable dm 2>&1)"
        status=$?
        set -e
        [ "$status" -ne 0 ] || fail "persona_require_launchable followed a symlinked runtime.json"
        case "$output" in
        *symlink*) ;;
        *) fail "the refusal of a symlinked runtime.json does not say so: $output" ;;
        esac
        rm -f "$personas/dm/runtime.json"
        mkdir -p "$personas/dm/runtime.json"
        set +e
        persona_require_launchable dm >/dev/null 2>&1
        status=$?
        set -e
        [ "$status" -ne 0 ] || fail "persona_require_launchable accepted a runtime.json that is a directory"
        rmdir "$personas/dm/runtime.json"

        #    The two shipped personas keep their existing behaviour through these
        #    settings: the real files are read at build time, so a change to
        #    either persona's behaviour has to go through this check.
        for pair in work dm; do
          cp "$personasTree/$pair/runtime.json" "$personas/$pair/runtime.json"
          persona_require_launchable "$pair" || fail "the shipped $pair runtime.json is unusable"
        done
        expect "work keeps a hard git identity" "required" "$(persona_runtime_field work gitIdentity)"
        expect "work keeps the Go toolchain" "true" "$(persona_runtime_field work go)"
        expect "work keeps the mediated nix scratch HOME" "true" "$(persona_runtime_field work mediatedNix)"
        expect "work keeps its own credentials" "local" "$(persona_auth_mode work)"
        expect "dm keeps identity optional" "optional" "$(persona_runtime_field dm gitIdentity)"
        expect "dm has no Go toolchain" "false" "$(persona_runtime_field dm go)"
        expect "dm has no mediated nix" "false" "$(persona_runtime_field dm mediatedNix)"
        expect "dm keeps the shared OAuth store" "shared" "$(persona_auth_mode dm)"
        rm -f "$personas/work/runtime.json" "$personas/dm/runtime.json"

        # 5. A third persona is DISCOVERED, gets the agent-<persona> dir, and --
        #    with no runtime settings of its own -- launches on the minimal
        #    defaults. There is no allow-list: nothing infers a persona to behave
        #    like work or dm.
        mkdir -p "$personas/alpha/agent"
        printf '{}\n' > "$personas/alpha/profile.base.json"
        expect "discovered personas incl. alpha" "$(printf 'alpha\ndm\nwork')" "$(persona_discover)"
        expect "alpha agent dir" "/var/lib/pi/.pi/agent-alpha" "$(agent_dir_for alpha)"
        persona_require_launchable alpha ||
          fail "a new persona with minimal defaults is not launchable"
        persona_require_launchable work || fail "work stopped being launchable with a third persona present"
        persona_require_launchable dm || fail "dm stopped being launchable with a third persona present"

        # 6. Unknown, reserved and malformed names are refused before any path is
        #    derived from them -- the pattern is what keeps a derived path inside
        #    $PERSONAS_DIR.
        for bad in nosuch "$PERSONA_SHARED_NAME" ../escape .. . -rf 'with space' Alpha alpha2 UPPER; do
          if persona_dir_for "$bad" >/dev/null 2>&1; then
            fail "persona_dir_for accepted '$bad' as a persona name"
          fi
        done
        set +e
        unknown="$(persona_require_launchable nosuch 2>&1)"
        status=$?
        set -e
        [ "$status" -ne 0 ] || fail "persona_require_launchable accepted an unknown persona name"
        case "$unknown" in
        *"Discovered personas:"*alpha*) ;;
        *) fail "the unknown-persona error does not list what WAS discovered: $unknown" ;;
        esac

        # 7. A persona directory that cannot be used is a HARD error, never a
        #    silently skipped entry: profile file, agent directory and the
        #    persona directory itself all have to be real, and the name has to be
        #    a persona name.
        broken() { # broken LABEL NEEDLE
          set +e
          output="$(persona_discover 2>&1)"
          status=$?
          set -e
          [ "$status" -ne 0 ] || fail "$1: persona_discover enumerated a broken persona instead of failing"
          case "$output" in
          *"$2"*) ;;
          *) fail "$1: the error does not name '$2': $output" ;;
          esac
        }

        mkdir -p "$personas/nofile/agent"
        broken "persona without a profile file" "nofile"
        rm -rf "$personas/nofile"

        mkdir -p "$personas/linkedprofile/agent"
        ln -s /etc/passwd "$personas/linkedprofile/profile.base.json"
        broken "persona whose profile is a symlink" "linkedprofile"
        rm -rf "$personas/linkedprofile"

        mkdir -p "$personas/linkedagent"
        printf '{}\n' > "$personas/linkedagent/profile.base.json"
        ln -s /etc "$personas/linkedagent/agent"
        broken "persona whose agent tree is a symlink" "linkedagent"
        rm -rf "$personas/linkedagent"

        mkdir -p "$personas/Bad_Name/agent"
        printf '{}\n' > "$personas/Bad_Name/profile.base.json"
        broken "persona directory whose name is not a persona name" "Bad_Name"
        rm -rf "$personas/Bad_Name"

        mkdir -p "$work/elsewhere/agent"
        printf '{}\n' > "$work/elsewhere/profile.base.json"
        ln -s "$work/elsewhere" "$personas/linkedpersona"
        broken "persona directory that is a symlink" "linkedpersona"
        rm -f "$personas/linkedpersona"

        # 8. The launcher has no per-persona case list left: the profile and the
        #    config tree come from the personas library, and no persona path is
        #    hardcoded anywhere in it.
        launcher=${launcherText}
        grep -Fq 'persona_require_launchable "$PROFILE_FLAG"' "$launcher" ||
          fail "the launcher no longer gates --profile through persona_require_launchable"
        grep -Fq 'BASE_PROFILE="$(persona_profile_for "$PROFILE_FLAG")"' "$launcher" ||
          fail "the launcher no longer derives the persona's nono profile from its name"
        grep -Fq 'CONFIG_AGENT_DIR="$(persona_config_dir_for "$PROFILE_FLAG")"' "$launcher" ||
          fail "the launcher no longer derives the persona's agent config tree from its name"
        if grep -Eq 'config/agent-dm|profiles/(work|dm|common)\.base\.json' "$launcher"; then
          fail "the launcher still hardcodes a persona path (profiles/*.base.json or config/agent*)"
        fi
        if grep -Eq 'SUPPORTED_PERSONAS|persona_supported|persona_require_supported' \
          "$launcher" "$shell" "$libs/personas/lib.sh"; then
          fail "the supported-personas allow-list is still present"
        fi
        #    The shipped personas' permission rules name the SAME agent dir the
        #    launcher derives (both the /var spelling and its /private realpath),
        #    and no legacy path is left behind.
        for pair in "work:$workPermissionConfig" "dm:$dmPermissionConfig"; do
          persona="''${pair%%:*}"
          config="''${pair#*:}"
          agent_dir="$(agent_dir_for "$persona")"
          jq -e --arg a "$agent_dir/agents/*" --arg b "/private$agent_dir/agents/*" \
            '.permission.path_write[$a] == "allow" and .permission.path_write[$b] == "allow"' \
            "$config" >/dev/null ||
            fail "$config does not allow writes in $agent_dir/agents/* (and its /private realpath)"
          jq -e --arg a "/var/lib/pi/.pi/agent/agents/*" \
            '.permission.path_write[$a] == null' "$config" >/dev/null ||
            fail "$config still names the legacy /var/lib/pi/.pi/agent/agents/* path"
        done

        # 9. No persona name is a behaviour switch any more: git identity, Go,
        #    the mediated nix scratch HOME and auth all come from that persona's
        #    runtime settings, in the launcher and in shell.sh alike.
        shell=${shellText}
        for script in "$launcher" "$shell"; do
          if grep -Eq '"\$PROFILE_FLAG" (=|!=) "(work|dm)"' "$script"; then
            fail "$(basename "$script") still branches on a persona name"
          fi
        done
        grep -Fq 'if [ "$GO_ENABLED" = "1" ]; then' "$launcher" ||
          fail "the launcher no longer derives the Go setup from the runtime settings"
        grep -Fq 'GO_ENV_EXPORTS="export GOCACHE' "$launcher" ||
          fail "the detached supervisor's Go exports are no longer settings-derived"
        grep -Fq 'GEN_ARGS_QUOTED="$(printf' "$launcher" ||
          fail "the detached supervisor no longer shares the foreground gen-profile arguments"
        grep -Fq '"''${EXTRA_GEN_ARGS[@]}"' "$launcher" ||
          fail "the detached supervisor no longer builds its gen-profile arguments from EXTRA_GEN_ARGS"
        [ "$(grep -c -F -- '--common-profile "$COMMON_PROFILE"' "$launcher")" = 1 ] ||
          fail "the shared gen-profile arguments no longer carry --common-profile (both call sites share them)"
        grep -Fq 'if persona_mediated_nix_enabled "$PROFILE_FLAG"; then' "$shell" ||
          fail "shell.sh no longer creates the mediated nix scratch HOME from the runtime settings"
        grep -Fq 'persona_require_launchable "$PROFILE_FLAG"' "$shell" ||
          fail "shell.sh no longer gates the run's recorded persona"
        grep -Fq 'if [ "$AUTH_MODE" = "shared" ]; then' "$launcher" ||
          fail "the launcher no longer derives shared-auth seeding from the runtime settings"
        #    Seeding is idempotent and never destructive: the persona's agent dir
        #    survives every launch, which is what makes `pi --resume` meaningful.
        if grep -Eq 'rm -[rf]* "?\$AGENT_DIR' "$launcher"; then
          fail "the launcher deletes the persona's agent dir, losing pi's session history"
        fi

        # 10. The legacy agent-dir alias. A host that installed this stack before
        #     the agent-<persona> hierarchy reaches its work state through ONE
        #     symlink -- `agent-work -> agent` -- created by
        #     agent-migrate-persona-state, which lives in nix/scripts and is not
        #     part of this stack or of the flake. The fixture below is exactly
        #     that layout, built in the check's own tree: nothing here touches a
        #     live /var/lib/pi.
        legacy="$work/pi/.pi"
        mkdir -p "$legacy/agent/agents"
        printf 'session history\n' >"$legacy/agent/agents/keep.md"
        ln -s agent "$legacy/agent-work"
        [ "$(readlink "$legacy/agent-work")" = "agent" ] ||
          fail "the fixture legacy alias is not a relative link to agent/"
        [ "$(realpath "$legacy/agent-work")" = "$(realpath "$legacy/agent")" ] ||
          fail "the fixture legacy alias does not resolve to the legacy directory"
        [ "$(cat "$legacy/agent-work/agents/keep.md")" = "session history" ] ||
          fail "the fixture legacy alias does not reach the existing state"
        #     The nono grant is the shared PARENT of every agent-<persona> dir,
        #     never a persona's own dir, so the alias and the directory it
        #     resolves to are both inside the one grant -- no symlink resolution
        #     can step outside the sandbox ceiling, and no rule needs the legacy
        #     spelling. The permission rules are keyed on the standard spelling a
        #     launch actually uses (pinned in 8).
        grep -Fq -- '--add "$FIXED_PI_HOME"' "$launcher" ||
          fail "the launcher no longer live-shares the shared .pi parent (FIXED_PI_HOME)"
        if grep -Fq -- '--add "$AGENT_DIR"' "$launcher"; then
          fail "the launcher grants a persona's agent dir by name instead of the shared parent"
        fi
        #     Nothing resolves, copies or recreates the legacy tree: no script
        #     names that path, and agent_dir_for only ever names the standard one.
        case "$(agent_dir_for work)" in
        "$FIXED_PI_HOME"/agent-work) ;;
        *) fail "agent_dir_for work no longer names the standard agent-work dir" ;;
        esac
        if grep -Fq -- '/var/lib/pi/.pi/agent/' "$launcher" "$shell" "$libs/agent-dirs/lib.sh"; then
          fail "a script still names the legacy /var/lib/pi/.pi/agent/ path"
        fi

        touch $out
      '';
}
