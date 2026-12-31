# picrophone modules whose behaviour is a request to the host-side helper:
# launched under node --test, then checked against the shipped bundle.

{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  # Startup diagnostics for extra-extensions.nix's
  # picrophoneOpenDiagnostics: deterministic under `node --test` with a fake
  # clock and a fake child, plus the source the build ships wired to it.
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

        # Byte-identical to what installPhase writes beside mac.ts.
        printf '%s' "$diagnostics" > "$work/open-diagnostics.mjs"
        cp "$diagnosticsTest" "$work/open-diagnostics.test.mjs"

        # Failure, timeout, connection, stop and cleanup decisions.
        (cd "$work" && node --test open-diagnostics.test.mjs) ||
          fail "the open-launch diagnostics tests failed"

        # The bundle carries the module as mac.ts imports it.
        native="$bundle/node_modules/picrophone/extension/voice/native"
        mac="$native/mac.ts"
        [ -f "$mac" ] || fail "the built bundle is missing $mac"
        cmp -s "$work/open-diagnostics.mjs" "$native/open-diagnostics.mjs" ||
          fail "the module beside mac.ts is not the payload this check ran"

        # One single-line wiring call carries the failure sink and the
        # socket release; the timeout is the module's own bound.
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

        # Stop must silence the pending timeout instead of reporting it.
        grep -A1 -F 'stopped = true;' "$mac" | grep -Fq 'launch.stopped();' ||
          fail "stop() does not tell the diagnostics the session is over"

        # Transcripts and audio never reach the log file.
        if grep -Fq 'JSON.stringify(obj)' "$mac"; then
          fail "mac.ts still logs whole STT messages (transcripts)"
        fi
        grep -Fq 'messageTypeName(obj)' "$mac" ||
          fail "STT logging does not reduce to the message type"

        touch $out
      '';

  # Playback diagnostics for extra-extensions.nix's
  # picrophoneTtsDiagnostics: deterministic under `node --test` against a fake
  # child, plus the source the build ships wired to it out to Pi's UI.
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

        # Byte-identical to what installPhase writes beside mac.ts.
        printf '%s' "$ttsDiagnostics" > "$work/tts-diagnostics.mjs"
        cp "$ttsDiagnosticsTest" "$work/tts-diagnostics.test.mjs"

        # Success, exit statuses, a signal, a stop, a timeout, the stderr tail
        # and the scrubber.
        (cd "$work" && node --test tts-diagnostics.test.mjs) ||
          fail "the tts playback diagnostics tests failed"

        native="$bundle/node_modules/picrophone/extension/voice/native"
        voice="$bundle/node_modules/picrophone/extension/voice"
        mac="$native/mac.ts"
        index="$bundle/node_modules/picrophone/extension/index.ts"
        [ -f "$mac" ] || fail "the built bundle is missing $mac"
        cmp -s "$work/tts-diagnostics.mjs" "$native/tts-diagnostics.mjs" ||
          fail "the module beside mac.ts is not the payload this check ran"

        # The synth itself never runs in the sandbox: speak() asks the host
        # helper instead.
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

        # The safety timer reports the timeout before the SIGKILL it fires.
        grep -A3 -F 'tts.timedOut();' "$mac" | grep -Fq 'child.kill("SIGKILL")' ||
          fail "the speak() safety timer does not end the run's timeout"

        # An intentional kill silences the warning it would otherwise raise.
        grep -A2 -F 'kill: () => {' "$mac" | grep -Fq 'tts.stopped();' ||
          fail "SpeakHandle.kill() does not tell the diagnostics the playback was stopped"

        # The sink travels from the UI to speak(), through the providers.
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

        # The spoken text is neither logged nor persisted.
        if grep -Eq 'log\([^)]*text' "$mac"; then
          fail "mac.ts logs the spoken text"
        fi
        if grep -Fq 'appendFileSync' "$work/tts-diagnostics.mjs"; then
          fail "the tts diagnostics module writes to disk"
        fi

        touch $out
      '';

  # picrophone's speech output goes to the host helper instead of a sandboxed
  # `picrophone tts` child (extra-extensions.nix's picrophoneTtsPlayback):
  # deterministic under `node --test` with a fake clock and socket, plus the
  # shipped source wired to it with the spoken text confined to the request.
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

        # Byte-identical to what installPhase writes beside mac.ts.
        printf '%s' "$ttsPlayback" > "$work/tts-playback.mjs"
        cp "$ttsPlaybackTest" "$work/tts-playback.test.mjs"

        # No helper, one request, a finished playback, a refusal, a broken
        # transport, a barge-in and the no-second-outcome rule.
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

        # The synth never runs in the sandbox, and the text is never an
        # argument to anything.
        if grep -Fq 'args.push("--voice", opts.voiceId);' "$mac"; then
          fail "mac.ts still builds the tts command line inside the sandbox"
        fi
        if grep -Fq 'spawn(BIN, args, { stdio: ["pipe", "ignore", "ignore"] });' "$mac"; then
          fail "speak() still spawns the tts binary inside the sandbox"
        fi

        # The spoken text reaches neither the log file nor a module's log.
        if grep -Eq 'log\([^)]*text' "$mac"; then
          fail "mac.ts logs the spoken text"
        fi
        if grep -Eq 'log\([^)]*(text|spoken)' "$work/tts-playback.mjs"; then
          fail "tts-playback.mjs logs the spoken text"
        fi

        touch $out
      '';

  # picrophone's launch request goes to the host helper instead of `open`
  # (extra-extensions.nix's picrophoneVoiceLaunch): deterministic under
  # `node --test` with a fake clock and socket, plus the shipped source wired
  # to it with no direct-open fallback.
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

        # Byte-identical to what installPhase writes beside mac.ts.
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

        # The sandbox never hands an app to LaunchServices itself: the app
        # bundle and executable are the helper's to choose.
        if grep -Fq 'spawn("open"' "$mac"; then
          fail "mac.ts still spawns open directly"
        fi
        if grep -Fq 'args.slice(0)' "$mac"; then
          fail "mac.ts sends the app bundle to the host helper"
        fi

        touch $out
      '';
}
