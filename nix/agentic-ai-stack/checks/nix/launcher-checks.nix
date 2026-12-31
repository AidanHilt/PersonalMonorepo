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
  commonLib = ../../scripts/lib-common.sh;
  piWritesLib = ../../scripts/libs/pi-writes/lib.sh;
  launcherPrepareLib = ../../scripts/libs/launcher-prepare/lib.sh;
in
{
  voice-flag =
    pkgs.runCommand "voice-flag-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.git
          pkgs.gnugrep
          pkgs.jq
        ];
      }
      ''
        set -eu

        fail() {
          echo "voice-flag-check FAIL: $*" >&2
          exit 1
        }

        launcher=${launcherText}
        shell_sh=${shellText}
        common_sh=${commonLib}
        work_profile=${../../personas/work/profile.base.json}
        dm_profile=${../../personas/dm/profile.base.json}
        common_profile=${../../personas/shared/common.base.json}
        stack=${../..}
        work="$PWD/work"
        mkdir -p "$work/home" "$work/tmp" "$work/bin" "$work/repo" "$work/mono"
        export HOME="$work/home"
        export TMPDIR="$work/tmp"

        cp -R "$stack" "$work/stack-elsewhere"
        chmod -R u+w "$work/stack-elsewhere"
        rm -f "$work/stack-elsewhere/personas/work/launch.json" \
          "$work/stack-elsewhere/personas/dm/launch.json"
        export PERSONAL_MONOREPO_LOCATION="$work/mono"
        export PI_STACK_INSTANCE="$work/stack-elsewhere"

        for tool in nono pi jq approval-helper voice-launch-helper keepass-retrieve-secret; do
          printf '#!/bin/sh\nexit 1\n' > "$work/bin/$tool"
          chmod +x "$work/bin/$tool"
        done
        export PI_STACK_NONO_BIN="$work/bin/nono"
        export PI_STACK_PI_BIN="$work/bin/pi"
        export PI_STACK_JQ_BIN="$work/bin/jq"
        export PI_STACK_APPROVAL_HELPER_BIN="$work/bin/approval-helper"
        export PI_STACK_VOICE_LAUNCH_HELPER_BIN="$work/bin/voice-launch-helper"
        export PI_STACK_KEEPASS_RETRIEVE_SECRET_BIN="$work/bin/keepass-retrieve-secret"
        printf 'ca\n' > "$work/ca-bundle.pem"
        export PI_STACK_CA_BUNDLE="$work/ca-bundle.pem"

        git -C "$work/repo" init -q
        git -C "$work/repo" config user.name "Voice Flag Check"
        git -C "$work/repo" config user.email "check@example.invalid"
        cd "$work/repo"

        for pair in linux:Linux darwin:Darwin; do
          plat="''${pair%%:*}"
          name="''${pair#*:}"
          mkdir -p "$work/uname-$plat"
          printf '#!%s\necho %s\n' "${pkgs.bash}/bin/bash" "$name" > "$work/uname-$plat/uname"
          chmod +x "$work/uname-$plat/uname"
        done

        resolved_nono_line() {
          label="$1"
          plat="$2"
          shift 2
          dry_out="$(PATH="$work/uname-$plat:$PATH" bash "$launcher" --dry-run "$@" 2>&1)" ||
            fail "$label: the launcher's --dry-run failed: $dry_out"
          printf '%s\n' "$dry_out" | grep -F -- '--allow-cwd' ||
            fail "$label: the launcher's --dry-run printed no resolved nono command: $dry_out"
        }

        dry_run() {
          label="$1"
          plat="$2"
          shift 2
          PATH="$work/uname-$plat:$PATH" bash "$launcher" --dry-run "$@" 2>&1 ||
            fail "$label: the launcher's --dry-run failed (see above)"
        }

        default_out="$(dry_run "default" darwin)"
        printf '%s\n' "$default_out" | grep -Fq -- 'off (no host-side launch helper' ||
          fail "--dry-run does not report voice as off by default: $default_out"
        if printf '%s\n' "$default_out" | grep -Fq -- '--allow-launch-services'; then
          fail "the launcher still passes nono's LaunchServices opt-in"
        fi

        voice_out="$(dry_run "voice" darwin --voice)"
        printf '%s\n' "$voice_out" | grep -Fq -- 'ON (macOS) -- would start the host-side voice-launch-helper' ||
          fail "--dry-run does not report the voice helper with --voice: $voice_out"
        if printf '%s\n' "$voice_out" | grep -Fq -- '--allow-launch-services'; then
          fail "--voice handed the sandbox LaunchServices access: $voice_out"
        fi

        set +e
        dry_out="$(PATH="$work/uname-linux:$PATH" bash "$launcher" --dry-run --voice 2>&1)"
        status=$?
        set -e
        [ "$status" -ne 0 ] ||
          fail "the launcher accepted --voice on a non-Darwin host (exit $status, output: $dry_out)"
        case "$dry_out" in
        *macOS-only*) ;;
        *) fail "the non-Darwin refusal does not say --voice is macOS-only: $dry_out" ;;
        esac

        set +e
        dry_out="$(PATH="$work/uname-darwin:$PATH" bash "$launcher" --dry-run --voice --detached 2>&1)"
        status=$?
        set -e
        [ "$status" -ne 0 ] ||
          fail "the launcher accepted --voice with --detached (exit $status, output: $dry_out)"
        case "$dry_out" in
        *--detached*) ;;
        *) fail "the --voice/--detached refusal does not name --detached: $dry_out" ;;
        esac

        detached_line="$(resolved_nono_line "detached" darwin --detached | grep -F -- '--detached')" ||
          fail "--dry-run --detached printed no --detached nono command line"
        if printf '%s\n' "$detached_line" | grep -Fq -- 'allow-launch-services'; then
          fail "--detached still carries a LaunchServices opt-in: $detached_line"
        fi

        for script in "$launcher" "$shell_sh" "$common_sh"; do
          if grep -Fq -- '--allow-launch-services' "$script"; then
            fail "$(basename "$script") still passes nono's LaunchServices opt-in"
          fi
          if grep -Fq 'launch_services_flag' "$script"; then
            fail "$(basename "$script") still records or reads the LaunchServices opt-in"
          fi
        done
        for profile in "$work_profile" "$dm_profile" "$common_profile"; do
          if grep -Fq 'allow_launch_services' "$profile"; then
            fail "$(basename "$profile") still opens nono's LaunchServices gate"
          fi
        done

        block_line="$(grep -n -F '# --- Voice: the host-side launch helper' "$launcher" | cut -d: -f1)"
        [ -n "$block_line" ] || fail "start-agent.sh no longer has a voice helper block"
        fg_line="$(grep -n -F 'if [ "$DETACHED_FLAG" != "1" ]; then' "$launcher" | cut -d: -f1)"
        [ -n "$fg_line" ] || fail "start-agent.sh no longer has a foreground branch"
        [ "$block_line" -gt "$fg_line" ] ||
          fail "the voice helper block is not inside the foreground branch"
        grep -Fq -- '--info-file "$VOICE_INFO_FILE" --parent-pid "$$"' "$launcher" ||
          fail "the voice helper is not started as a child of this launcher"
        grep -Fq '"$EXTRA_EXT_PATH/node_modules/picrophone-darwin/bin/Picrophone.app"' "$launcher" ||
          fail "the voice helper is not given the pinned pi-extra-extensions app bundle"
        grep -Fq 'VOICE_GEN_ARGS=(--unix-socket "$PI_VOICE_LAUNCH_SOCKET")' "$launcher" ||
          fail "the generated profile is no longer granted connect access to exactly the helper's socket"
        grep -Fq 'export PI_VOICE_LAUNCH_SOCKET PI_VOICE_LAUNCH_TOKEN' "$launcher" ||
          fail "the voice helper's socket and token no longer reach pi through the environment"
        if grep -Fq -- '--token' "$launcher"; then
          fail "start-agent.sh puts a token on a command line"
        fi
        helper_line="$(grep -n -F -- '--info-file "$VOICE_INFO_FILE"' "$launcher" | cut -d: -f1)"
        gen_line="$(grep -n -F '"$GEN_PROFILE_SH" --base "$BASE_PROFILE"' "$launcher" | head -1 | cut -d: -f1)"
        [ -n "$helper_line" ] && [ -n "$gen_line" ] && [ "$helper_line" -lt "$gen_line" ] ||
          fail "the voice helper's socket is not bound before the profile that grants it is generated"

        touch $out
      '';

  auth-seeding =
    pkgs.runCommand "auth-seeding-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.jq
        ];
        launcher = launcherText;
      }
      ''
        set -eu

        fail() {
          echo "auth-seeding-check FAIL: $*" >&2
          exit 1
        }

        launcher=${launcherText}
        work="$PWD/work"
        mkdir -p "$work/pi/.pi"
        export FIXED_PI_HOME="$work/pi/.pi"
        export FIXED_WEB_SEARCH_FILE="$work/pi/.pi/web-search.json"

        # shellcheck source=/dev/null
        . ${piWritesLib}
        # shellcheck source=/dev/null
        . ${launcherPrepareLib}

        sudo() {
          shift 2
          "$@"
        }

        auth_json() { jq -c . "$1"; }

        agent_dir="$work/pi/.pi/agent-alpha"
        mkdir -p "$agent_dir"
        seed_shared_auth_link "$agent_dir" >/dev/null 2>&1
        [ -f "$FIXED_PI_HOME/auth.json" ] || fail "the shared auth store was not created"
        [ "$(auth_json "$FIXED_PI_HOME/auth.json")" = "{}" ] ||
          fail "the created shared auth store is not an empty JSON object"
        [ "$(stat -c %a "$FIXED_PI_HOME/auth.json")" = "600" ] ||
          fail "the created shared auth store is not mode 0600"
        [ -L "$agent_dir/auth.json" ] || fail "the persona's auth.json was not linked to the shared store"
        [ "$(readlink "$agent_dir/auth.json")" = "$FIXED_PI_HOME/auth.json" ] ||
          fail "the persona's auth.json links somewhere other than the shared store"

        printf '{"tokens":{"openai":"keep-me"}}\n' > "$FIXED_PI_HOME/auth.json"
        agent_two="$work/pi/.pi/agent-beta"
        mkdir -p "$agent_two"
        seed_shared_auth_link "$agent_two" >/dev/null 2>&1
        [ "$(auth_json "$FIXED_PI_HOME/auth.json")" = '{"tokens":{"openai":"keep-me"}}' ] ||
          fail "an existing shared auth store was overwritten"
        [ -L "$agent_two/auth.json" ] || fail "a second persona did not get the shared-auth link"

        agent_three="$work/pi/.pi/agent-gamma"
        mkdir -p "$agent_three"
        printf '{"own":"login"}\n' > "$agent_three/auth.json"
        chmod 600 "$agent_three/auth.json"
        seed_shared_auth_link "$agent_three" >/dev/null 2>&1
        [ -L "$agent_three/auth.json" ] && fail "an existing real auth.json was replaced by a symlink"
        [ "$(auth_json "$agent_three/auth.json")" = '{"own":"login"}' ] ||
          fail "an existing real auth.json was modified"
        [ "$(stat -c %a "$agent_three/auth.json")" = "600" ] ||
          fail "an existing real auth.json lost its mode"

        agent_four="$work/pi/.pi/agent-delta"
        mkdir -p "$agent_four"
        printf '{}\n' > "$work/elsewhere-auth.json"
        ln -s "$work/elsewhere-auth.json" "$agent_four/auth.json"
        seed_shared_auth_link "$agent_four" >/dev/null 2>&1
        [ "$(readlink "$agent_four/auth.json")" = "$work/elsewhere-auth.json" ] ||
          fail "an existing auth.json link was retargeted"

        [ "$(grep -c -F 'seed_shared_auth_link "$AGENT_DIR"' "$launcher")" = 1 ] ||
          fail "the launcher no longer has exactly one seed_shared_auth_link call site"
        grep -Fq 'if [ "$AUTH_MODE" = "shared" ]; then' "$launcher" ||
          fail "the launcher no longer gates shared-auth seeding on the runtime setting"
        grep -Fq 'AUTH_MODE="$(persona_auth_mode "$PROFILE_FLAG")"' "$launcher" ||
          fail "the launcher no longer resolves the persona's auth mode"
        if awk '/^seed_shared_auth_link\(\)/,/^}/' "${launcherPrepareLib}" | grep -Eq '\bcat\b'; then
          fail "the shared-auth seeding reads a credential file"
        fi

        touch $out
      '';
}
