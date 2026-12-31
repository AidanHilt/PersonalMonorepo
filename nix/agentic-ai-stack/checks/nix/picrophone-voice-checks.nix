{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  picrophone-wake-phrases =
    pkgs.runCommand "picrophone-wake-phrases-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.nodejs_24
        ];
        wakePhrases = self.packages.${system}.pi-extra-extensions.picrophoneWakePhrases;
        wakePhrasesTest = ../javascript/wake-phrases.test.mjs;
        bundle = self.packages.${system}.pi-extra-extensions;
      }
      ''
        set -eu
        work="$PWD/work"
        mkdir -p "$work/home" "$work/tmp"
        export HOME="$work/home"
        export TMPDIR="$work/tmp"

        fail() {
          echo "picrophone-wake-phrases-check FAIL: $*" >&2
          exit 1
        }

        printf '%s' "$wakePhrases" > "$work/wake-phrases.mjs"
        cp "$wakePhrasesTest" "$work/wake-phrases.test.mjs"

        (cd "$work" && node --test wake-phrases.test.mjs) ||
          fail "the wake-phrase tests failed"

        native="$bundle/node_modules/picrophone/extension/voice/native"
        index="$bundle/node_modules/picrophone/extension/index.ts"
        [ -f "$native/wake-phrases.mjs" ] || fail "the built bundle is missing $native/wake-phrases.mjs"
        [ -f "$index" ] || fail "the built bundle is missing $index"
        cmp -s "$work/wake-phrases.mjs" "$native/wake-phrases.mjs" ||
          fail "the module beside mac.ts is not the payload this check ran"

        for needle in \
          'from "./voice/native/wake-phrases.mjs"' \
          'const wake = detectWake(' \
          'detectWake(text, wakePhrases(), "start")' \
          'const interruption = detectWake(' \
          'detectWake(text, wakePhrases(), "anywhere")' \
          'wake.rest' \
          'if (!wake.heard) {' \
          'playChime("blip");' \
          'wakeOverride = parsed.phrases;' \
          'pi.registerCommand("wake", {'
        do
          grep -Fq "$needle" "$index" ||
            fail "index.ts is not wired to the wake phrases ('$needle' absent)"
        done

        stop_line=$(grep -n 'if (muted ? containsStopWord(text) : isStopWord(text)) {' "$index" | head -1 | cut -d: -f1)
        mute_line=$(grep -n 'if (isMuteWord(text)) {' "$index" | head -1 | cut -d: -f1)
        gate_line=$(grep -n 'const wake = detectWake(' "$index" | head -1 | cut -d: -f1)
        [ -n "$stop_line" ] && [ -n "$mute_line" ] && [ -n "$gate_line" ] ||
          fail "index.ts no longer decides stop, mute and wake in one place"
        [ "$stop_line" -lt "$gate_line" ] ||
          fail "the wake gate runs before the stop word, so a bare stop would be ignored"
        [ "$mute_line" -lt "$gate_line" ] ||
          fail "the wake gate swallowed the bare mute word"

        touch $out
      '';

  picrophone-ack-timer =
    pkgs.runCommand "picrophone-ack-timer-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.nodejs_24
        ];
        ackTimer = self.packages.${system}.pi-extra-extensions.picrophoneAckTimer;
        ackTimerTest = ../javascript/ack-timer.test.mjs;
        bundle = self.packages.${system}.pi-extra-extensions;
      }
      ''
        set -eu
        work="$PWD/work"
        mkdir -p "$work/home" "$work/tmp"
        export HOME="$work/home"
        export TMPDIR="$work/tmp"

        fail() {
          echo "picrophone-ack-timer-check FAIL: $*" >&2
          exit 1
        }

        printf '%s' "$ackTimer" > "$work/ack-timer.mjs"
        cp "$ackTimerTest" "$work/ack-timer.test.mjs"

        (cd "$work" && node --test ack-timer.test.mjs) ||
          fail "the acknowledgment timer tests failed"

        native="$bundle/node_modules/picrophone/extension/voice/native"
        index="$bundle/node_modules/picrophone/extension/index.ts"
        [ -f "$native/ack-timer.mjs" ] || fail "the built bundle is missing $native/ack-timer.mjs"
        [ -f "$index" ] || fail "the built bundle is missing $index"
        cmp -s "$work/ack-timer.mjs" "$native/ack-timer.mjs" ||
          fail "the module beside mac.ts is not the payload this check ran"

        for needle in \
          'from "./voice/native/ack-timer.mjs"' \
          'from "./voice/native/acknowledgments.mjs"' \
          'startAcknowledgment(ctx);' \
          'stopAcknowledgment("the reply started speaking");' \
          'stopAcknowledgment("the turn ended");' \
          'stopAcknowledgment("voice mode stopped");' \
          'stopAcknowledgment("speech was interrupted");' \
          'ack?.cancel(reason);' \
          'acknowledge: (phrase) => enqueueSpeak(phrase, ctx, "acknowledgment"),' \
          'createAcknowledgments({' \
          'lastResort: ACK_PHRASES' \
          'process.env.PI_CODING_AGENT_DIR' \
          'acknowledgments.resolve(lastIncoming)' \
          'phrases: acknowledgmentPhrases(ctx),' \
          'pi.on("message_start", async (event, ctx) => {' \
          'if (describeMessage(event.message) === null) return;' \
          'ack?.notice(acknowledgmentPhrases(ctx));'
        do
          grep -Fq "$needle" "$index" ||
            fail "index.ts is not wired to the acknowledgment ('$needle' absent)"
        done

        [ "$(grep -Fc 'stopAcknowledgment("the reply started speaking");' "$index")" -ge 2 ] ||
          fail "a reply no longer cancels the pending acknowledgment"

        for gone in 'cues?.hum()' 'stopHum' 'humming';
        do
          if grep -Fq "$gone" "$index"; then
            fail "index.ts still carries the hum ('$gone' present)"
          fi
        done

        touch $out
      '';

  picrophone-acknowledgments =
    pkgs.runCommand "picrophone-acknowledgments-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.nodejs_24
        ];
        acknowledgments = self.packages.${system}.pi-extra-extensions.picrophoneAcknowledgments;
        acknowledgmentsTest = ../javascript/acknowledgments.test.mjs;
        acknowledgmentsDefault = ../../extensions/patches/picrophone/acknowledgments.yaml;
        bundle = self.packages.${system}.pi-extra-extensions;
      }
      ''
        set -eu
        work="$PWD/work"
        mkdir -p "$work/home" "$work/tmp" "$work/node_modules"
        export HOME="$work/home"
        export TMPDIR="$work/tmp"

        fail() {
          echo "picrophone-acknowledgments-check FAIL: $*" >&2
          exit 1
        }

        printf '%s' "$acknowledgments" > "$work/acknowledgments.mjs"
        cp "$acknowledgmentsDefault" "$work/acknowledgments.yaml"
        cp "$acknowledgmentsTest" "$work/acknowledgments.test.mjs"
        # The parser is the real one the built extension resolves, taken from the
        # bundle: the harness proves it is importable, not that it exists.
        cp -RL "$bundle/node_modules/yaml" "$work/node_modules/yaml"
        [ -f "$work/node_modules/yaml/package.json" ] ||
          fail "the built bundle carries no yaml package for the parser to resolve"

        (cd "$work" && node --test acknowledgments.test.mjs) ||
          fail "the acknowledgment-pool tests failed"

        native="$bundle/node_modules/picrophone/extension/voice/native"
        index="$bundle/node_modules/picrophone/extension/index.ts"
        for f in "$native/acknowledgments.mjs" "$native/acknowledgments.yaml" "$index";
        do
          [ -f "$f" ] || fail "the built bundle is missing $f"
        done
        cmp -s "$work/acknowledgments.mjs" "$native/acknowledgments.mjs" ||
          fail "the module beside mac.ts is not the payload this check ran"
        cmp -s "$acknowledgmentsDefault" "$native/acknowledgments.yaml" ||
          fail "the phrase file beside mac.ts is not the shipped one this check ran"

        for needle in \
          'from "./voice/native/acknowledgments.mjs"' \
          'createAcknowledgments({' \
          'lastResort: ACK_PHRASES' \
          'acknowledgments.resolve(lastIncoming)' \
          'phrases: acknowledgmentPhrases(ctx),' \
          'if (resolved.problem) ctx.ui.notify("picrophone: " + resolved.problem, "warning");' \
          'pi.on("message_start", async (event, ctx) => {' \
          'ack?.notice(acknowledgmentPhrases(ctx));'
        do
          grep -Fq "$needle" "$index" ||
            fail "index.ts is not wired to the acknowledgment pools ('$needle' absent)"
        done

        start_line=$(grep -n 'startAcknowledgment(ctx);' "$index" | head -1 | cut -d: -f1)
        notice_line=$(grep -n 'ack?.notice(acknowledgmentPhrases(ctx));' "$index" | head -1 | cut -d: -f1)
        [ -n "$start_line" ] && [ -n "$notice_line" ] ||
          fail "index.ts no longer starts the acknowledgment and retargets its pool in one place"
        [ "$notice_line" -gt "$start_line" ] ||
          fail "the acknowledgment pool is retargeted before the turn's timer exists"

        grep -Fq 'rules:' "$native/acknowledgments.yaml" ||
          fail "the shipped phrase file carries no rules section"

        touch $out
      '';

  picrophone-voice-settings =
    pkgs.runCommand "picrophone-voice-settings-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.nodejs_24
        ];
        voiceConfig = self.packages.${system}.pi-extra-extensions.picrophoneVoiceConfig;
        voiceConfigTest = ../javascript/voice-config.test.mjs;
        wakePhrases = self.packages.${system}.pi-extra-extensions.picrophoneWakePhrases;
        helper = pkgs.writeText "voice-launch-helper-source.go" (
          let
            dir = ../../helpers/voice-launch-helper;
            sources = builtins.sort builtins.lessThan (
              builtins.attrNames (
                pkgs.lib.filterAttrs (
                  name: type:
                  type == "regular" && pkgs.lib.hasSuffix ".go" name && !(pkgs.lib.hasSuffix "_test.go" name)
                ) (builtins.readDir dir)
              )
            );
          in
          builtins.concatStringsSep "\n" (map (name: builtins.readFile (dir + "/${name}")) sources)
        );
        bundle = self.packages.${system}.pi-extra-extensions;
      }
      ''
        set -eu
        work="$PWD/work"
        mkdir -p "$work/home" "$work/tmp"
        export HOME="$work/home"
        export TMPDIR="$work/tmp"

        fail() {
          echo "picrophone-voice-settings-check FAIL: $*" >&2
          exit 1
        }

        printf '%s' "$voiceConfig" > "$work/voice-config.mjs"
        printf '%s' "$wakePhrases" > "$work/wake-phrases.mjs"
        cp "$voiceConfigTest" "$work/voice-config.test.mjs"

        (cd "$work" && node --test voice-config.test.mjs) ||
          fail "the voice settings tests failed"

        native="$bundle/node_modules/picrophone/extension/voice/native"
        index="$bundle/node_modules/picrophone/extension/index.ts"
        mac="$native/mac.ts"
        system="$bundle/node_modules/picrophone/extension/voice/tts/system.ts"
        protocol="$bundle/node_modules/picrophone/extension/voice/protocol.ts"
        for f in "$native/voice-config.mjs" "$index" "$mac" "$system" "$protocol";
        do
          [ -f "$f" ] || fail "the built bundle is missing $f"
        done
        cmp -s "$work/voice-config.mjs" "$native/voice-config.mjs" ||
          fail "the module beside mac.ts is not the payload this check ran"

        for needle in \
          'from "./voice/native/voice-config.mjs"' \
          'system: Type.Optional(' \
          'rate: Type.Optional(Type.Number({ minimum: TTS_RATE_MIN, maximum: TTS_RATE_MAX })),' \
          'phrases: Type.Optional(' \
          'system: { voice: DEFAULT_TTS_VOICE, rate: DEFAULT_TTS_RATE }' \
          'wake: { phrases: DEFAULT_WAKE_PHRASES.slice() }' \
          'const settings = resolveVoiceSettings(cfg);' \
          'voiceId: settings.voice, rate: settings.rate' \
          'resolveVoiceSettings(readConfig().config).wakePhrases' \
          '...systemSpeak(), warn'
        do
          grep -Fq "$needle" "$index" ||
            fail "index.ts does not carry the voice settings ('$needle' absent)"
        done

        grep -Fq 'DEFAULT_TTS_VOICE = "com.apple.voice.compact.en-GB.Daniel"' "$work/voice-config.mjs" ||
          fail "the stack no longer defaults to the installed compact en-GB voice"
        printf '%s' 'com.apple.voice.compact.en-GB.Daniel' |
          grep -Eq '^[A-Za-z0-9 ._:-]{1,64}$' ||
          fail "the default voice is not a voice identifier the host helper accepts"
        grep -Fq 'ttsVoicePattern' "$helper" ||
          fail "the host helper no longer validates the voice identifier"

        grep -Fq 'rate?: number;' "$protocol" || fail "SpeakOptions has no rate"
        grep -Fq 'voiceId: opts.voiceId, rate: opts.rate, warn: opts.warn' "$system" ||
          fail "the system provider does not pass the voice and rate on"
        grep -Fq 'rate: opts.rate,' "$mac" || fail "mac.ts does not hand the rate to the helper"
        if grep -Fq 'args.push("--rate"' "$mac"; then
          fail "mac.ts still builds a tts command line inside the sandbox"
        fi

        grep -Fq 'TTS_RATE_MIN = 0.5' "$work/voice-config.mjs" ||
          fail "the extension's rate window no longer starts at 0.5"
        grep -Fq 'TTS_RATE_MAX = 2.0' "$work/voice-config.mjs" ||
          fail "the extension's rate window no longer ends at 2.0"
        grep -Fq 'ttsRateMin = 0.5' "$helper" ||
          fail "the host helper's rate window no longer starts at 0.5"
        grep -Fq 'ttsRateMax = 2.0' "$helper" ||
          fail "the host helper's rate window no longer ends at 2.0"

        grep -Fq 'avDefaultRate = 0.5' "$helper" ||
          fail "the host helper's AV default rate is no longer 0.5"
        grep -Fq 'sayDefaultWPM = 175' "$helper" ||
          fail "the host helper's say default rate is no longer 175 words per minute"
        grep -Fq 'nativeRate(o.engine, o.rate)' "$helper" ||
          fail "the host helper no longer translates the rate factor before its argv"

        grep -Fq 'only av and say have a rate' "$work/voice-config.mjs" ||
          fail "the voice notice no longer says which engines take a rate"

        touch $out
      '';

  picrophone-follow-up-window =
    pkgs.runCommand "picrophone-follow-up-window-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.nodejs_24
        ];
        followUpWindow = self.packages.${system}.pi-extra-extensions.picrophoneFollowUpWindow;
        followUpWindowTest = ../javascript/follow-up-window.test.mjs;
        bundle = self.packages.${system}.pi-extra-extensions;
      }
      ''
        set -eu
        work="$PWD/work"
        mkdir -p "$work/home" "$work/tmp"
        export HOME="$work/home"
        export TMPDIR="$work/tmp"

        fail() {
          echo "picrophone-follow-up-window-check FAIL: $*" >&2
          exit 1
        }

        printf '%s' "$followUpWindow" > "$work/follow-up-window.mjs"
        cp "$followUpWindowTest" "$work/follow-up-window.test.mjs"

        (cd "$work" && node --test follow-up-window.test.mjs) ||
          fail "the follow-up window tests failed"

        native="$bundle/node_modules/picrophone/extension/voice/native"
        index="$bundle/node_modules/picrophone/extension/index.ts"
        [ -f "$native/follow-up-window.mjs" ] || fail "the built bundle is missing $native/follow-up-window.mjs"
        [ -f "$index" ] || fail "the built bundle is missing $index"
        cmp -s "$work/follow-up-window.mjs" "$native/follow-up-window.mjs" ||
          fail "the module beside mac.ts is not the payload this check ran"

        for needle in \
          'from "./voice/native/follow-up-window.mjs"' \
          'createFollowUpWindow({ windowMs: FOLLOW_UP_WINDOW_MS })' \
          'if (!replySpoken) return;' \
          'followUp.arm();' \
          'if (kind === "reply") replySpoken = true;' \
          'enqueueSpeak(phrase, ctx, "acknowledgment")' \
          'if (!followUp.isOpen()) break;' \
          'followUp.close("the next turn started");' \
          'followUp.close("speech was interrupted");' \
          'followUp.close("voice mode stopped");' \
          'replySpoken = false;' \
          'function bargeIn(ctx: ExtensionContext) {' \
          'const played = speaking !== null || replySpoken || followUp.isOpen();' \
          'if (!played) return;' \
          'if (!interruption.rest) {' \
          'bargeIn(ctx);' \
          'turnInterrupted = true;' \
          'turnInterrupted = false;' \
          'if (!streamedTurn && !turnInterrupted) {'
        do
          grep -Fq "$needle" "$index" ||
            fail "index.ts is not wired to the follow-up window ('$needle' absent)"
        done

        [ "$(grep -Fc 'enqueueSpeak(phrase, ctx, "acknowledgment")' "$index")" = 1 ] ||
          fail "the acknowledgment is no longer queued as an acknowledgment"
        [ "$(grep -Fc 'replySpoken = true;' "$index")" = 1 ] ||
          fail "the reply is recorded in more than one place"

        [ "$(grep -Fc 'openFollowUp();' "$index")" = 2 ] ||
          fail "index.ts does not arm the follow-up window at both reply outcomes"
        [ "$(grep -Fc 'followUp.close(' "$index")" = 3 ] ||
          fail "index.ts does not close the follow-up window on a new turn, a barge-in and voice off"
        [ "$(grep -Fc 'if (!followUp.isOpen()) break;' "$index")" = 1 ] ||
          fail "the follow-up window is consulted nowhere but the wake gate"

        # The wake phrase alone and the stop word on a partial and on a final
        # transcript are the three barge-ins; the wake phrase plus a request still
        # submits instead, so a barge-in never speaks the request for it.
        [ "$(grep -Fc 'bargeIn(ctx);' "$index")" = 3 ] ||
          fail "index.ts does not route the wake phrase alone and both stop-word transcripts through the barge-in"
        [ "$(grep -Fc 'handleStop(ctx);' "$index")" = 2 ] ||
          fail "index.ts calls handleStop outside the barge-in and the wake-phrase-plus-request branch"
        [ "$(grep -Fc 'void deliverSpoken(' "$index")" = 3 ] ||
          fail "index.ts submits a transcript from somewhere other than the follow-up gate, the barge-in request and the wake-phrase request"
        if grep -Fq 'if (!interruption.heard || !interruption.rest) break;' "$index"; then
          fail "index.ts still ignores the wake phrase spoken on its own during playback"
        fi

        played_line=$(grep -n 'if (!played) return;' "$index" | head -1 | cut -d: -f1)
        armed_line=$(grep -n 'followUp.arm();' "$index" | tail -1 | cut -d: -f1)
        wake_alone_line=$(grep -n 'if (!interruption.rest) {' "$index" | head -1 | cut -d: -f1)
        barge_line=$(grep -n 'bargeIn(ctx);' "$index" | tail -1 | cut -d: -f1)
        [ -n "$played_line" ] && [ -n "$armed_line" ] && [ -n "$wake_alone_line" ] && [ -n "$barge_line" ] ||
          fail "index.ts no longer decides the barge-in hand-back in one place"
        [ "$played_line" -lt "$armed_line" ] ||
          fail "the barge-in arms the follow-up window without checking it interrupted any playback"
        [ "$wake_alone_line" -lt "$barge_line" ] ||
          fail "the wake phrase alone does not reach the barge-in"
        request_line=$(grep -n 'interruption.rest' "$index" | tail -1 | cut -d: -f1)
        [ -n "$request_line" ] && [ "$barge_line" -lt "$request_line" ] ||
          fail "the wake phrase plus a request no longer interrupts the reply before submitting the request"

        stop_line=$(grep -n 'if (muted ? containsStopWord(text) : isStopWord(text)) {' "$index" | head -1 | cut -d: -f1)
        mute_line=$(grep -n 'if (isMuteWord(text)) {' "$index" | head -1 | cut -d: -f1)
        gate_line=$(grep -n 'const wake = detectWake(' "$index" | head -1 | cut -d: -f1)
        follow_line=$(grep -n 'if (!followUp.isOpen()) break;' "$index" | head -1 | cut -d: -f1)
        [ -n "$stop_line" ] && [ -n "$mute_line" ] && [ -n "$gate_line" ] && [ -n "$follow_line" ] ||
          fail "index.ts no longer decides stop, mute and the wake gate in one place"
        [ "$stop_line" -lt "$follow_line" ] ||
          fail "the follow-up window runs before the stop word"
        [ "$mute_line" -lt "$follow_line" ] ||
          fail "the follow-up window swallowed the bare mute word"
        [ "$gate_line" -lt "$follow_line" ] ||
          fail "the follow-up window runs before the wake gate"

        touch $out
      '';
}
