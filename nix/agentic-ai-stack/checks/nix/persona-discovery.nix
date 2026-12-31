{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

let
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
        cp "$libCommon" "$stack/scripts/lib-common.sh"
        cp -R "$libs" "$stack/scripts/libs"
        printf '{}\n' > "$personas/shared/common.base.json"
        printf '{}\n' > "$personas/shared/web-search.json"
        for persona in work dm; do
          printf '{}\n' > "$personas/$persona/profile.base.json"
        done
        printf '# personas\n' > "$personas/README.md"

        export PERSONAL_MONOREPO_LOCATION="$work/mono"
        . "$stack/scripts/lib-common.sh"

        mkdir -p "$personas/.scratch/agent"
        expect "discovered personas" "$(printf 'dm\nwork')" "$(persona_discover)"
        if persona_discover | grep -q -x -e "$PERSONA_SHARED_NAME" -e .scratch; then
          fail "persona_discover enumerated the reserved shared directory or a .* scratch directory"
        fi
        rmdir "$personas/.scratch/agent" "$personas/.scratch"

        expect "work profile" "$personas/work/profile.base.json" "$(persona_profile_for work)"
        expect "dm profile" "$personas/dm/profile.base.json" "$(persona_profile_for dm)"
        expect "work config tree" "$personas/work/agent" "$(persona_config_dir_for work)"
        expect "dm config tree" "$personas/dm/agent" "$(persona_config_dir_for dm)"
        expect "work runtime settings" "$personas/work/runtime.json" "$(persona_runtime_file_for work)"
        expect "shared nono base" "$personas/shared/common.base.json" "$COMMON_PROFILE"
        expect "shared web-search config" "$personas/shared/web-search.json" "$CONFIG_WEB_SEARCH"
        expect "shared base name" "pi-sandbox-common" "$COMMON_PROFILE_NAME"
        expect "shared agent config tree" "$personas/shared/agent" "$SHARED_AGENT_DIR"
        expect "absent shared agent config tree" "" "$(persona_shared_agent_problem)"
        if [ -d "$personas/shared/agent" ]; then
          fail "the fixture shared agent config tree must start absent"
        fi

        mkdir -p "$personas/shared/agent/skills/shared"
        printf '{}\n' > "$personas/shared/agent/settings.json"
        expect "present shared agent config tree" "" "$(persona_shared_agent_problem)"
        persona_require_launchable work || fail "a present shared agent config tree broke a launch"
        mv "$personas/shared/agent" "$work/shared-agent-elsewhere"
        ln -s "$work/shared-agent-elsewhere" "$personas/shared/agent"
        set +e
        output="$(persona_require_launchable work 2>&1)"
        status=$?
        set -e
        [ "$status" -ne 0 ] || fail "persona_require_launchable followed a symlinked shared agent config tree"
        case "$output" in
        *"shared agent config tree"*symlink*) ;;
        *) fail "the refusal of a symlinked shared agent config tree does not name it: $output" ;;
        esac
        rm -f "$personas/shared/agent"
        printf 'not a tree\n' > "$personas/shared/agent"
        set +e
        output="$(persona_require_launchable work 2>&1)"
        status=$?
        set -e
        [ "$status" -ne 0 ] || fail "persona_require_launchable layered a shared agent config path that is a file"
        case "$output" in
        *"shared agent config tree"*"not a directory"*) ;;
        *) fail "the refusal of a shared agent config path that is a file does not say so: $output" ;;
        esac
        rm -f "$personas/shared/agent"
        mv "$work/shared-agent-elsewhere" "$personas/shared/agent"

        expect "work agent dir" "/var/lib/pi/.pi/agent-work" "$(agent_dir_for work)"
        expect "dm agent dir" "/var/lib/pi/.pi/agent-dm" "$(agent_dir_for dm)"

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

        printf '{ "go": true }\n' > "$personas/dm/runtime.json"
        expect "partial file keeps the gitIdentity default" "optional" \
          "$(persona_runtime_field dm gitIdentity)"
        expect "partial file keeps the auth default" "shared" "$(persona_auth_mode dm)"
        expect "partial file keeps go" "true" "$(persona_runtime_field dm go)"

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

        mkdir -p "$personas/alpha/agent"
        printf '{}\n' > "$personas/alpha/profile.base.json"
        expect "discovered personas incl. alpha" "$(printf 'alpha\ndm\nwork')" "$(persona_discover)"
        expect "alpha agent dir" "/var/lib/pi/.pi/agent-alpha" "$(agent_dir_for alpha)"
        persona_require_launchable alpha ||
          fail "a new persona with minimal defaults is not launchable"
        persona_require_launchable work || fail "work stopped being launchable with a third persona present"
        persona_require_launchable dm || fail "dm stopped being launchable with a third persona present"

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
        if grep -Eq 'rm -[rf]* "?\$AGENT_DIR' "$launcher"; then
          fail "the launcher deletes the persona's agent dir, losing pi's session history"
        fi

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
        grep -Fq -- '--add "$FIXED_PI_HOME"' "$launcher" ||
          fail "the launcher no longer live-shares the shared .pi parent (FIXED_PI_HOME)"
        if grep -Fq -- '--add "$AGENT_DIR"' "$launcher"; then
          fail "the launcher grants a persona's agent dir by name instead of the shared parent"
        fi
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
