{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  picrophone-open-diagnostics =
    pkgs.runCommand "picrophone-open-diagnostics-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.nodejs_24
        ];
        diagnostics = self.packages.${system}.pi-extra-extensions.picrophoneOpenDiagnostics;
        diagnosticsTest = ../javascript/open-diagnostics.test.mjs;
        bundle = self.packages.${system}.pi-extra-extensions;
      }
      ''
        set -eu
        work="$PWD/work"
        mkdir -p "$work/home" "$work/tmp"
        export HOME="$work/home"
        export TMPDIR="$work/tmp"

        fail() {
          echo "picrophone-open-diagnostics-check FAIL: $*" >&2
          exit 1
        }

        printf '%s' "$diagnostics" > "$work/open-diagnostics.mjs"
        cp "$diagnosticsTest" "$work/open-diagnostics.test.mjs"

        (cd "$work" && node --test open-diagnostics.test.mjs) ||
          fail "the open-launch diagnostics tests failed"

        native="$bundle/node_modules/picrophone/extension/voice/native"
        mac="$native/mac.ts"
        [ -f "$mac" ] || fail "the built bundle is missing $mac"
        cmp -s "$work/open-diagnostics.mjs" "$native/open-diagnostics.mjs" ||
          fail "the module beside mac.ts is not the payload this check ran"

        grep -Fq 'createOpenLaunch({ timeoutMs: OPEN_CONNECT_TIMEOUT_MS, log, onMessage, cleanup })' "$mac" ||
          fail "mac.ts does not wire the diagnostics to open, the warn sink and cleanup"

        for needle in \
          'from "./open-diagnostics.mjs"' \
          'launch.track(child)' \
          'launch.connected()' \
          'launch.stopped()' \
          'launch.spawnFailed(e)' \
          'launch.exited(code, signal)' \
          'launch.listenFailed('
        do
          grep -Fq "$needle" "$mac" ||
            fail "mac.ts is not wired to the diagnostics ('$needle' absent)"
        done

        grep -A1 -F 'stopped = true;' "$mac" | grep -Fq 'launch.stopped();' ||
          fail "stop() does not tell the diagnostics the session is over"

        if grep -Fq 'JSON.stringify(obj)' "$mac"; then
          fail "mac.ts still logs whole STT messages (transcripts)"
        fi
        grep -Fq 'messageTypeName(obj)' "$mac" ||
          fail "STT logging does not reduce to the message type"

        touch $out
      '';

  picrophone-tts-diagnostics =
    pkgs.runCommand "picrophone-tts-diagnostics-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.nodejs_24
        ];
        ttsDiagnostics = self.packages.${system}.pi-extra-extensions.picrophoneTtsDiagnostics;
        ttsDiagnosticsTest = ../javascript/tts-diagnostics.test.mjs;
        bundle = self.packages.${system}.pi-extra-extensions;
      }
      ''
        set -eu
        work="$PWD/work"
        mkdir -p "$work/home" "$work/tmp"
        export HOME="$work/home"
        export TMPDIR="$work/tmp"

        fail() {
          echo "picrophone-tts-diagnostics-check FAIL: $*" >&2
          exit 1
        }

        printf '%s' "$ttsDiagnostics" > "$work/tts-diagnostics.mjs"
        cp "$ttsDiagnosticsTest" "$work/tts-diagnostics.test.mjs"

        (cd "$work" && node --test tts-diagnostics.test.mjs) ||
          fail "the tts playback diagnostics tests failed"

        native="$bundle/node_modules/picrophone/extension/voice/native"
        voice="$bundle/node_modules/picrophone/extension/voice"
        mac="$native/mac.ts"
        index="$bundle/node_modules/picrophone/extension/index.ts"
        [ -f "$mac" ] || fail "the built bundle is missing $mac"
        cmp -s "$work/tts-diagnostics.mjs" "$native/tts-diagnostics.mjs" ||
          fail "the module beside mac.ts is not the payload this check ran"

        if grep -Fq 'spawn(BIN, args, { stdio: ["pipe", "ignore", "ignore"] });' "$mac"; then
          fail "speak() still spawns the tts binary inside the sandbox"
        fi

        for needle in \
          'from "./tts-diagnostics.mjs"' \
          'createTtsRun({' \
          'warn: opts.warn' \
          'redact: redactSpokenText(text)' \
          'tts.track(child)' \
          'tts.exited(code, signal)' \
          'tts.spawnFailed(e)' \
          'tts.timedOut()' \
          'tts.stopped()'
        do
          grep -Fq "$needle" "$mac" ||
            fail "mac.ts is not wired to the tts diagnostics ('$needle' absent)"
        done

        grep -A3 -F 'tts.timedOut();' "$mac" | grep -Fq 'child.kill("SIGKILL")' ||
          fail "the speak() safety timer does not end the run's timeout"

        grep -A2 -F 'kill: () => {' "$mac" | grep -Fq 'tts.stopped();' ||
          fail "SpeakHandle.kill() does not tell the diagnostics the playback was stopped"

        grep -Fq 'warn?: (message: string) => void;' "$voice/protocol.ts" ||
          fail "SpeakOptions carries no warn sink"
        for provider in "$voice/tts/system.ts" "$voice/tts/qwen.ts"; do
          grep -Fq 'warn: opts.warn' "$provider" ||
            fail "$(basename "$provider") does not pass the warn sink to speak()"
        done
        grep -Fq 'ctx.ui.notify("picrophone: " + message, "error")' "$index" ||
          fail "index.ts does not route the tts warning to Pi's UI"
        [ "$(grep -Fc 'warn })' "$index")" = 2 ] ||
          fail "not both speak() calls in index.ts carry the warn sink"

        if grep -Eq 'log\([^)]*text' "$mac"; then
          fail "mac.ts logs the spoken text"
        fi
        if grep -Fq 'appendFileSync' "$work/tts-diagnostics.mjs"; then
          fail "the tts diagnostics module writes to disk"
        fi

        touch $out
      '';

  picrophone-tts-playback =
    pkgs.runCommand "picrophone-tts-playback-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.nodejs_24
        ];
        ttsPlayback = self.packages.${system}.pi-extra-extensions.picrophoneTtsPlayback;
        ttsPlaybackTest = ../javascript/tts-playback.test.mjs;
        bundle = self.packages.${system}.pi-extra-extensions;
      }
      ''
        set -eu
        work="$PWD/work"
        mkdir -p "$work/home" "$work/tmp"
        export HOME="$work/home"
        export TMPDIR="$work/tmp"

        fail() {
          echo "picrophone-tts-playback-check FAIL: $*" >&2
          exit 1
        }

        printf '%s' "$ttsPlayback" > "$work/tts-playback.mjs"
        cp "$ttsPlaybackTest" "$work/tts-playback.test.mjs"

        (cd "$work" && node --test tts-playback.test.mjs) ||
          fail "the tts playback request tests failed"

        native="$bundle/node_modules/picrophone/extension/voice/native"
        mac="$native/mac.ts"
        [ -f "$mac" ] || fail "the built bundle is missing $mac"
        cmp -s "$work/tts-playback.mjs" "$native/tts-playback.mjs" ||
          fail "the module beside mac.ts is not the payload this check ran"

        for needle in \
          'from "./tts-playback.mjs"' \
          'requestTtsPlayback({' \
          'tts.track(child);'
        do
          grep -Fq "$needle" "$mac" ||
            fail "mac.ts is not wired to the host helper ('$needle' absent)"
        done

        if grep -Fq 'args.push("--voice", opts.voiceId);' "$mac"; then
          fail "mac.ts still builds the tts command line inside the sandbox"
        fi
        if grep -Fq 'spawn(BIN, args, { stdio: ["pipe", "ignore", "ignore"] });' "$mac"; then
          fail "speak() still spawns the tts binary inside the sandbox"
        fi

        if grep -Eq 'log\([^)]*text' "$mac"; then
          fail "mac.ts logs the spoken text"
        fi
        if grep -Eq 'log\([^)]*(text|spoken)' "$work/tts-playback.mjs"; then
          fail "tts-playback.mjs logs the spoken text"
        fi

        touch $out
      '';

  picrophone-voice-launch =
    pkgs.runCommand "picrophone-voice-launch-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.nodejs_24
        ];
        voiceLaunch = self.packages.${system}.pi-extra-extensions.picrophoneVoiceLaunch;
        voiceLaunchTest = ../javascript/voice-launch.test.mjs;
        bundle = self.packages.${system}.pi-extra-extensions;
      }
      ''
        set -eu
        work="$PWD/work"
        mkdir -p "$work/home" "$work/tmp"
        export HOME="$work/home"
        export TMPDIR="$work/tmp"

        fail() {
          echo "picrophone-voice-launch-check FAIL: $*" >&2
          exit 1
        }

        printf '%s' "$voiceLaunch" > "$work/voice-launch.mjs"
        cp "$voiceLaunchTest" "$work/voice-launch.test.mjs"

        (cd "$work" && node --test voice-launch.test.mjs) ||
          fail "the voice launch request tests failed"

        native="$bundle/node_modules/picrophone/extension/voice/native"
        mac="$native/mac.ts"
        [ -f "$mac" ] || fail "the built bundle is missing $mac"
        cmp -s "$work/voice-launch.mjs" "$native/voice-launch.mjs" ||
          fail "the module beside mac.ts is not the payload this check ran"

        for needle in \
          'from "./voice-launch.mjs"' \
          'requestVoiceLaunch({ argv: args.slice(3), log })' \
          'launch.track(child);'
        do
          grep -Fq "$needle" "$mac" ||
            fail "mac.ts is not wired to the host helper ('$needle' absent)"
        done

        if grep -Fq 'spawn("open"' "$mac"; then
          fail "mac.ts still spawns open directly"
        fi
        if grep -Fq 'args.slice(0)' "$mac"; then
          fail "mac.ts sends the app bundle to the host helper"
        fi

        touch $out
      '';
}
