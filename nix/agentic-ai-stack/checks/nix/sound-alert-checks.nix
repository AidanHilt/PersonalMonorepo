{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

let
  lib = pkgs.lib;
  bundle = self.packages.${system}.pi-extra-extensions;
  soundLib = ../../scripts/libs/launcher-sound/lib.sh;
  detachedLib = ../../scripts/libs/launcher-detached/lib.sh;
  commonLib = ../../scripts/lib-common.sh;
  launcher = pkgs.writeText "start-agent-assembled.sh" (
    self.inputs.scripts.lib.assembleScript {
      name = "start-agent";
      text = builtins.readFile ../../scripts/start-agent.sh;
      customLibraryDir = ../../scripts/libs;
    }
  );
in
{
  sound-alert-module =
    pkgs.runCommand "sound-alert-module-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.nodejs_24
        ];
        systemAlert = bundle.piSoundNotifyCustomSystemAlert;
        systemAlertTest = ../javascript/system-alert.test.mjs;
        bundlePath = bundle;
      }
      ''
        set -eu
        work="$PWD/work"
        mkdir -p "$work"

        fail() {
          echo "sound-alert-module-check FAIL: $*" >&2
          exit 1
        }

        printf '%s' "$systemAlert" > "$work/system-alert.mjs"
        cp "$systemAlertTest" "$work/system-alert.test.mjs"

        (cd "$work" && node --test system-alert.test.mjs) ||
          fail "the fixed-alert request tests failed"

        if grep -Fq 'child_process' "$work/system-alert.mjs"; then
          fail "system-alert.mjs can spawn a process, so the sandboxed path could fall back to its own playback"
        fi
        grep -Fq 'SOUND_ALERT_SOCKET_VAR = "PI_SOUND_ALERT_SOCKET"' "$work/system-alert.mjs" ||
          fail "system-alert.mjs no longer names the helper's socket variable"
        grep -Fq 'isTTY' "$work/system-alert.mjs" ||
          fail "the Linux path no longer requires an interactive terminal for the bell"
        if grep -Fq 'PI_SOUND_ALERT_TOKEN' "$work/system-alert.mjs" && ! grep -Fq 'JSON.stringify({ token })' "$work/system-alert.mjs"; then
          fail "the token is no longer the only field of the request"
        fi

        package="$bundlePath/pi-sound-notify-custom"
        [ -f "$package/index.ts" ] || fail "the bundle has no $package/index.ts"
        [ -f "$package/system-alert.mjs" ] ||
          fail "the bundle has no $package/system-alert.mjs, so index.ts cannot import it"
        [ -f "$bundlePath/node_modules/@john95ac/pi-sound-notify-custom/system-alert.mjs" ] ||
          fail "the shared node_modules copy carries no system-alert.mjs"
        for needle in \
          'from "./system-alert.mjs"' \
          'if (params.file === SYSTEM_ALERT_FILE) {' \
          'systemAlertToolResult(await playSystemAlert({ env: process.env }))'; do
          grep -Fq "$needle" "$package/index.ts" ||
            fail "the patched index.ts lost the fixed-alert branch ('$needle' absent)"
        done
        [ "$(grep -Fc 'playSystemAlert(' "$package/index.ts")" = 1 ] ||
          fail "index.ts calls the host alert from more than the one sound_play branch"

        for tool in sound_list sound_config sound_album_select; do
          grep -Fq "name: \"$tool\"" "$package/index.ts" ||
            fail "the patch dropped the upstream $tool tool"
        done

        touch $out
      '';

  sound-alert-behavior =
    pkgs.runCommand "sound-alert-behavior-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gawk
          pkgs.gnugrep
          pkgs.jq
        ];
        harness = ../../tests/sound-alert-launcher.test.sh;
        libCommon = ../../scripts/lib-common.sh;
        libs = ../../scripts/libs;
      }
      ''
        set -eu
        root="$PWD/stack"
        mkdir -p "$root/tests" "$root/scripts"
        awk -v bash="${pkgs.bash}/bin/bash" '
          $0 == "#!/usr/bin/env bash" { print "#!" bash; next }
          { print }
        ' "$harness" > "$root/tests/sound-alert-launcher.test.sh"
        cp "$libCommon" "$root/scripts/lib-common.sh"
        cp -R "$libs" "$root/scripts/libs"
        bash "$root/tests/sound-alert-launcher.test.sh"
        touch $out
      '';

  sound-alert-launcher =
    pkgs.runCommand "sound-alert-launcher-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.gnused
        ];
        launcher = launcher;
        inherit
          soundLib
          detachedLib
          commonLib
          ;
      }
      ''
        set -eu

        fail() {
          echo "sound-alert-launcher-check FAIL: $*" >&2
          exit 1
        }

        launcher=${launcher}
        sound_lib=${soundLib}
        detached_lib=${detachedLib}
        common_lib=${commonLib}

        grep -Fq 'SOUND_GEN_ARGS=(--unix-socket "$PI_SOUND_ALERT_SOCKET")' "$launcher" ||
          fail "the generated profile is no longer granted connect access to exactly the alert helper's socket"
        grep -Fq 'export PI_SOUND_ALERT_SOCKET PI_SOUND_ALERT_TOKEN' "$launcher" ||
          fail "the alert helper's socket and token no longer reach pi through the environment"
        grep -Fq 'PRESERVE_LIST="$PRESERVE_LIST,PI_SOUND_ALERT_SOCKET,PI_SOUND_ALERT_TOKEN"' "$launcher" ||
          fail "the alert helper's variables are no longer preserved through sudo"
        if grep -Fq -- '--token' "$launcher" "$detached_lib"; then
          fail "a launcher puts the alert token on a command line"
        fi
        if grep -Eq 'PI_SOUND_ALERT_TOKEN.*>>?"\$' "$launcher" "$detached_lib"; then
          fail "a launcher writes the alert token into a log"
        fi

        helper_line="$(grep -n -F 'SOUND_GEN_ARGS=(--unix-socket "$PI_SOUND_ALERT_SOCKET")' "$launcher" | cut -d: -f1)"
        gen_line="$(grep -n -F '"$GEN_PROFILE_SH" --base "$BASE_PROFILE"' "$launcher" | tail -1 | cut -d: -f1)"
        [ -n "$helper_line" ] && [ -n "$gen_line" ] && [ "$helper_line" -lt "$gen_line" ] ||
          fail "the alert helper's socket is not bound before the profile that grants it is generated"

        grep -Fq 'kill "$SOUND_HELPER_PID" 2>/dev/null || true' "$launcher" ||
          fail "the foreground launch no longer tears the alert helper down with it"
        grep -Fq 'rm -f "$SOUND_INFO_FILE"' "$launcher" ||
          fail "the foreground launch no longer removes the alert helper's info file"
        grep -Fq -- '--parent-pid "$$"' "$sound_lib" ||
          fail "the alert helper is no longer tied to the process that started it"

        grep -Fq 'SOUND_ALERT_ARGS=(--unix-socket "\$PI_SOUND_ALERT_SOCKET")' "$detached_lib" ||
          fail "the detached supervisor no longer derives the socket grant from the helper's environment"
        grep -Fq 'start_sound_alert_helper' "$detached_lib" ||
          fail "the detached wrapper no longer starts the alert helper as the invoker"
        grep -Fq 'kill "\$SOUND_HELPER_PID" 2>/dev/null || true' "$detached_lib" ||
          fail "the detached wrapper no longer tears the alert helper down after the session"
        order_helper="$(grep -n -F 'start_sound_alert_helper' "$detached_lib" | cut -d: -f1)"
        order_approval="$(grep -n -F 'start_approval_helper "$HELPER_INFO_FILE"' "$detached_lib" | cut -d: -f1)"
        [ -n "$order_helper" ] && [ -n "$order_approval" ] && [ "$order_helper" -lt "$order_approval" ] ||
          fail "the detached wrapper starts the approval helper before the alert helper, so a silent alert failure would look like a healthy launch"
        if grep -Eq 'TOKEN=' "$detached_lib"; then
          fail "the detached wrapper writes the alert token into a generated script"
        fi
        grep -Fq 'unix-socket' "$detached_lib" ||
          fail "the detached supervisor grants no socket for the alert helper"

        grep -Fq 'launcher-sound/lib.sh' "$common_lib" ||
          fail "lib-common.sh does not source the sound launcher library, so the detached wrapper cannot start the helper"
        grep -Fq 'seed_default_sound_config' "$launcher" ||
          fail "the launcher no longer ensures the silent default sound config"
        grep -Fq 'test -e "$config"' "$launcher" ||
          fail "the silent default sound config is no longer written only when absent"

        touch $out
      '';
}
