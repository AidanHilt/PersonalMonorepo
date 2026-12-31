{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  picrophone-wake-barge-in =
    pkgs.runCommand "picrophone-wake-barge-in-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.nodejs_24
        ];
        wakeBargeIn = self.packages.${system}.pi-extra-extensions.picrophoneWakeBargeIn;
        wakeBargeInTest = ../javascript/wake-barge-in.test.mjs;
        wakePhrases = self.packages.${system}.pi-extra-extensions.picrophoneWakePhrases;
        bundle = self.packages.${system}.pi-extra-extensions;
      }
      ''
        set -eu
        work="$PWD/work"
        mkdir -p "$work/home" "$work/tmp"
        export HOME="$work/home"
        export TMPDIR="$work/tmp"

        fail() {
          echo "picrophone-wake-barge-in-check FAIL: $*" >&2
          exit 1
        }

        printf '%s' "$wakeBargeIn" > "$work/wake-barge-in.mjs"
        printf '%s' "$wakePhrases" > "$work/wake-phrases.mjs"
        cp "$wakeBargeInTest" "$work/wake-barge-in.test.mjs"

        (cd "$work" && node --test wake-barge-in.test.mjs) ||
          fail "the wake-phrase barge-in tests failed"

        native="$bundle/node_modules/picrophone/extension/voice/native"
        index="$bundle/node_modules/picrophone/extension/index.ts"
        [ -f "$native/wake-barge-in.mjs" ] || fail "the built bundle is missing $native/wake-barge-in.mjs"
        [ -f "$index" ] || fail "the built bundle is missing $index"
        cmp -s "$work/wake-barge-in.mjs" "$native/wake-barge-in.mjs" ||
          fail "the module beside mac.ts is not the payload this check ran"

        for needle in \
          'from "./voice/native/wake-barge-in.mjs"' \
          'const wakeBargeIn = createWakeBargeIn();' \
          'if (wakeBargeIn.partial(msg.text, wakePhrases())) bargeIn(ctx, { keepUtterance: true });' \
          'const resumed = wakeBargeIn.final(text, wakePhrases());' \
          'if (resumed.action === "stop") bargeIn(ctx);' \
          'void deliverSpoken(`''${MIC_PREFIX}''${resumed.request}`, ctx);' \
          'if (keepUtterance) stopPlayback();' \
          'function stopPlayback(): number {' \
          'const gen = stopPlayback();' \
          'handleStop(ctx, { keepUtterance });'
        do
          grep -Fq "$needle" "$index" ||
            fail "index.ts is not wired to the wake-phrase barge-in ('$needle' absent)"
        done

        [ "$(grep -Fc 'wakeBargeIn.clear();' "$index")" = 4 ] ||
          fail "a flushing barge-in, a mute, a voice stop and a new turn must each drop a pending wake phrase"
        [ "$(grep -Fc 'void deliverSpoken(' "$index")" = 3 ] ||
          fail "index.ts submits the request a partial started from somewhere other than the wake-phrase request"
        if grep -Fq 'const interruption = detectWake(' "$index"; then
          fail "index.ts still decides the wake phrase heard during playback on its own"
        fi
        if grep -Fq 'detectWake(text, wakePhrases(), "anywhere")' "$index"; then
          fail "index.ts still reads the wake phrase heard during playback itself"
        fi

        stop_line=$(grep -n 'if (muted ? containsStopWord(msg.text) : isStopWord(msg.text)) {' "$index" | head -1 | cut -d: -f1)
        partial_line=$(grep -n 'if (wakeBargeIn.partial(msg.text, wakePhrases()))' "$index" | head -1 | cut -d: -f1)
        resume_line=$(grep -n 'const resumed = wakeBargeIn.final(' "$index" | head -1 | cut -d: -f1)
        alone_line=$(grep -n 'if (resumed.action === "stop") bargeIn(ctx);' "$index" | head -1 | cut -d: -f1)
        request_line=$(grep -n 'void deliverSpoken(`''${MIC_PREFIX}''${resumed.request}`, ctx);' "$index" | head -1 | cut -d: -f1)
        [ -n "$stop_line" ] && [ -n "$partial_line" ] && [ -n "$resume_line" ] &&
          [ -n "$alone_line" ] && [ -n "$request_line" ] ||
          fail "index.ts no longer decides the wake-phrase barge-in, the utterance and the phrase alone in one place"
        [ "$stop_line" -lt "$partial_line" ] ||
          fail "the wake-phrase barge-in runs before the stop word"
        [ "$partial_line" -lt "$resume_line" ] ||
          fail "index.ts resumes the kept utterance before a partial could have barged in on its phrase"
        [ "$alone_line" -lt "$request_line" ] ||
          fail "the wake phrase alone does not stop the reply before the request that follows it is submitted"

        touch $out
      '';
}
