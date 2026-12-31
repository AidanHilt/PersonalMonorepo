#!/usr/bin/env bash
cp "$PICROPHONE_FOLLOW_UP_WINDOW" "$macDir/follow-up-window.mjs"
cp "$PICROPHONE_WAKE_BARGE_IN" "$macDir/wake-barge-in.mjs"

substituteInPlace "$indexTs" \
  --replace $'import { ACK_DELAY_MS, createAcknowledgment } from "./voice/native/ack-timer.mjs";' \
  $'import { ACK_DELAY_MS, createAcknowledgment } from "./voice/native/ack-timer.mjs";\nimport { FOLLOW_UP_WINDOW_MS, createFollowUpWindow } from "./voice/native/follow-up-window.mjs";'

substituteInPlace "$indexTs" \
  --replace $'import { DEFAULT_WAKE_PHRASES, detectWake, parseWakeArgument } from "./voice/native/wake-phrases.mjs";' \
  $'import { createWakeBargeIn } from "./voice/native/wake-barge-in.mjs";\nimport { DEFAULT_WAKE_PHRASES, detectWake, parseWakeArgument } from "./voice/native/wake-phrases.mjs";'

substituteInPlace "$indexTs" \
  --replace $'\tlet ack: { start: () => void; cancel: (reason: string) => void } | null = null;' \
  $'\tlet ack: { start: () => void; cancel: (reason: string) => void } | null = null;\n\n\t// Ordinary speech needs no wake phrase for one minute after a reply\'s\n\t// playback finished (see follow-up-window.mjs), and every completed reply\n\t// restarts that minute.\n\tconst followUp = createFollowUpWindow({ windowMs: FOLLOW_UP_WINDOW_MS });\n\tlet replySpoken = false;\n\t// A wake phrase said while our own playback runs barges in on the partial\n\t// transcript (see wake-barge-in.mjs): the playback stops, the utterance it\n\t// opened does not, so its final transcript still carries the request.\n\tconst wakeBargeIn = createWakeBargeIn();\n\t// Set by every interruption of our own turn, so the abort\'s agent_end does not\n\t// read the cut-short reply back aloud.\n\tlet turnInterrupted = false;\n\n\tfunction openFollowUp() {\n\t\tif (!replySpoken) return;\n\t\tfollowUp.arm();\n\t}\n\n\t// A barge-in that cuts our own playback short hands the turn back the way a\n\t// finished reply does, so the request that follows needs no wake phrase. This\n\t// is the second arm point beside a finished reply, and it renews rather than\n\t// revokes a window that is already open. A stop with nothing of ours playing\n\t// and no window open is an ordinary interrupt. `keepUtterance` is the wake\n\t// phrase\'s own barge-in: the playback stops, the transcript does not.\n\tfunction bargeIn(ctx: ExtensionContext, { keepUtterance = false }: { keepUtterance?: boolean } = {}) {\n\t\tconst played = speaking !== null || replySpoken || followUp.isOpen();\n\t\thandleStop(ctx, { keepUtterance });\n\t\t// The wake phrase opens a request of its own, so its window opens even when\n\t\t// nothing of ours was playing.\n\t\tif (!played && !keepUtterance) return;\n\t\tfollowUp.arm();\n\t}'

substituteInPlace "$indexTs" \
  --replace $'\tfunction enqueueSpeak(text: string, ctx: ExtensionContext) {\n\t\tconst spoken = toSpeakable(text);\n\t\tif (!spoken) return;\n\t\tstopAcknowledgment("the reply started speaking");' \
  $'\tfunction enqueueSpeak(\n\t\ttext: string,\n\t\tctx: ExtensionContext,\n\t\tkind: "reply" | "acknowledgment" = "reply",\n\t) {\n\t\tconst spoken = toSpeakable(text);\n\t\tif (!spoken) return;\n\t\tif (kind === "reply") replySpoken = true;\n\t\tstopAcknowledgment("the reply started speaking");'

substituteInPlace "$indexTs" \
  --replace $'\t\t\tacknowledge: (phrase) => enqueueSpeak(phrase, ctx),' \
  $'\t\t\tacknowledge: (phrase) => enqueueSpeak(phrase, ctx, "acknowledgment"),'

substituteInPlace "$indexTs" \
  --replace $'\t\t\tif (!generating && state === "speaking") setState("listening", ctx);' \
  $'\t\t\tif (!generating && state === "speaking") {\n\t\t\t\tsetState("listening", ctx);\n\t\t\t\topenFollowUp();\n\t\t\t}'

substituteInPlace "$indexTs" \
  --replace $'\t\tif (!speaking && speakQueue.length === 0) {\n\t\t\tstopAcknowledgment("the turn ended");' \
  $'\t\tif (!speaking && speakQueue.length === 0) {\n\t\t\tstopAcknowledgment("the turn ended");\n\t\t\topenFollowUp();'

substituteInPlace "$indexTs" \
  --replace $'\t\tgenerating = true;\n\t\tstreamedTurn = false;' \
  $'\t\tgenerating = true;\n\t\tstreamedTurn = false;\n\t\treplySpoken = false;\n\t\tturnInterrupted = false;\n\t\twakeBargeIn.clear();\n\t\tfollowUp.close("the next turn started");'

# The agent_end fallback speaks the whole assistant message when streaming
# delivered nothing; after an interruption that message is the reply the user
# just cut short.
substituteInPlace "$indexTs" \
  --replace $'\t\tif (!streamedTurn) {' \
  $'\t\tif (!streamedTurn && !turnInterrupted) {'

substituteInPlace "$indexTs" \
  --replace $'\t\tstopAcknowledgment("speech was interrupted");\n\t\tif (!ctx.isIdle()) ctx.abort();' \
  $'\t\tstopAcknowledgment("speech was interrupted");\n\t\tturnInterrupted = true;\n\t\tfollowUp.close("speech was interrupted");\n\t\tif (!ctx.isIdle()) ctx.abort();'

substituteInPlace "$indexTs" \
  --replace $'\tfunction handleStop(ctx: ExtensionContext) {\n\t\tclearSpeakQueue();' \
  $'\tfunction handleStop(ctx: ExtensionContext, { keepUtterance = false }: { keepUtterance?: boolean } = {}) {\n\t\t// Flushing the readback gives up the transcript with it; a barge-in on the\n\t\t// phrase that opened that transcript does not.\n\t\tif (keepUtterance) stopPlayback();\n\t\telse {\n\t\t\twakeBargeIn.clear();\n\t\t\tclearSpeakQueue();\n\t\t}'

# Stopping playback and flushing the transcript are separate: a wake phrase
# heard in a partial stops the readback but keeps the utterance, whose final
# transcript is the request. The echo flush that would drop it is cancelled.
substituteInPlace "$indexTs" \
  --replace $'\t// Flush queued + active readback (stop word, new turn, voice off).\n\tfunction clearSpeakQueue() {\n\t\tspeakQueue.length = 0;\n\t\tstreamer.reset();\n\t\tspeaking?.kill();\n\t\tspeaking = null;\n\t\tsuppressInputUntil = Date.now() + TTS_TAIL_MS;\n\t\t// Flush echo captured during playback, after the tail passes.\n\t\tconst gen = ++speakGen;\n\t\tsetTimeout(() => {\n\t\t\tif (gen === speakGen && !speaking) stt?.reset();\n\t\t}, TTS_TAIL_MS);\n\t}' \
  $'\t// Stop queued + active readback, cancelling any echo flush already scheduled\n\t// for it. The transcript in progress survives.\n\tfunction stopPlayback(): number {\n\t\tspeakQueue.length = 0;\n\t\tstreamer.reset();\n\t\tspeaking?.kill();\n\t\tspeaking = null;\n\t\tsuppressInputUntil = Date.now() + TTS_TAIL_MS;\n\t\treturn ++speakGen;\n\t}\n\n\t// Flush queued + active readback and the echo it left (stop word, new turn,\n\t// voice off).\n\tfunction clearSpeakQueue() {\n\t\tconst gen = stopPlayback();\n\t\t// Flush echo captured during playback, after the tail passes.\n\t\tsetTimeout(() => {\n\t\t\tif (gen === speakGen && !speaking) stt?.reset();\n\t\t}, TTS_TAIL_MS);\n\t}'

substituteInPlace "$indexTs" \
  --replace $'\t\tmicMuted = on;\n\t\tpartial = "";' \
  $'\t\tmicMuted = on;\n\t\tpartial = "";\n\t\twakeBargeIn.clear();'

# A stop word, spoken or transcribed during our own playback, is a barge-in: it
# hands the turn back with the follow-up window open, like the wake phrase alone
# below. Outside playback it stays an ordinary interrupt.
substituteInPlace "$indexTs" \
  --replace $'\t\t\t\tconst muted = inputMuted();\n\t\t\t\tif (muted ? containsStopWord(msg.text) : isStopWord(msg.text)) {\n\t\t\t\t\thandleStop(ctx);' \
  $'\t\t\t\tconst muted = inputMuted();\n\t\t\t\tif (muted ? containsStopWord(msg.text) : isStopWord(msg.text)) {\n\t\t\t\t\tbargeIn(ctx);'

substituteInPlace "$indexTs" \
  --replace $'\t\t\t\t// Stop/barge-in works even during our own speech (loose match).\n\t\t\t\tif (muted ? containsStopWord(text) : isStopWord(text)) {\n\t\t\t\t\thandleStop(ctx);' \
  $'\t\t\t\t// Stop/barge-in works even during our own speech (loose match).\n\t\t\t\tif (muted ? containsStopWord(text) : isStopWord(text)) {\n\t\t\t\t\tbargeIn(ctx);'

# The wake phrase is heard while the reply is still playing, but its utterance is
# kept: only the playback stops here, and the request that follows it arrives
# with the final transcript.
substituteInPlace "$indexTs" \
  --replace $'\t\t\t\tif (muted) break; // ignore our own TTS echo; only a stop word is heard' \
  $'\t\t\t\tif (muted) {\n\t\t\t\t\tif (wakeBargeIn.partial(msg.text, wakePhrases())) bargeIn(ctx, { keepUtterance: true });\n\t\t\t\t\tbreak;\n\t\t\t\t}'

substituteInPlace "$indexTs" \
  --replace $'\t\t\t\tconst text = msg.text.trim();\n\t\t\t\tif (!text) break;' \
  $'\t\t\t\tconst text = msg.text.trim();\n\t\t\t\t// A phrase heard in a partial already stopped the playback: this\n\t\t\t\t// transcript is what that utterance added to it.\n\t\t\t\tconst resumed = wakeBargeIn.final(text, wakePhrases());\n\t\t\t\tif (!text) break;'

# The wake phrase plus a request submits the words after it and stops the reply;
# the phrase alone only stops the reply and leaves the follow-up window open, so
# the request spoken next needs no phrase of its own.
substituteInPlace "$indexTs" \
  --replace $'\t\t\t\tif (muted) {\n\t\t\t\t\tconst interruption = detectWake(text, wakePhrases(), "anywhere");\n\t\t\t\t\tif (!interruption.heard || !interruption.rest) break;\n\t\t\t\t\thandleStop(ctx);\n\t\t\t\t\tvoid deliverSpoken(`${MIC_PREFIX}${interruption.rest}`, ctx);\n\t\t\t\t\tbreak;\n\t\t\t\t}' \
  $'\t\t\t\tif (muted) {\n\t\t\t\t\tif (resumed.action === "stop") bargeIn(ctx);\n\t\t\t\t\tif (resumed.action === "submit") {\n\t\t\t\t\t\thandleStop(ctx);\n\t\t\t\t\t\tvoid deliverSpoken(`${MIC_PREFIX}${resumed.request}`, ctx);\n\t\t\t\t\t}\n\t\t\t\t\tbreak;\n\t\t\t\t}'

substituteInPlace "$indexTs" \
  --replace $'\t\tstopAcknowledgment("voice mode stopped");\n\t\tclearSpeakQueue();' \
  $'\t\tstopAcknowledgment("voice mode stopped");\n\t\tfollowUp.close("voice mode stopped");\n\t\twakeBargeIn.clear();\n\t\tclearSpeakQueue();'

substituteInPlace "$indexTs" \
  --replace $'\t\t\t\tif (!wake.heard) break;' \
  $'\t\t\t\tif (!wake.heard) {\n\t\t\t\t\tif (!followUp.isOpen()) break;\n\t\t\t\t\tvoid deliverSpoken(`${MIC_PREFIX}${text}`, ctx);\n\t\t\t\t\tbreak;\n\t\t\t\t}'

for needle in \
  'from "./voice/native/follow-up-window.mjs"' \
  'from "./voice/native/wake-barge-in.mjs"' \
  'createFollowUpWindow({ windowMs: FOLLOW_UP_WINDOW_MS })' \
  'createWakeBargeIn();' \
  'if (kind === "reply") replySpoken = true;' \
  'enqueueSpeak(phrase, ctx, "acknowledgment")' \
  'if (!followUp.isOpen()) break;' \
  'followUp.close("the next turn started");' \
  'followUp.close("speech was interrupted");' \
  'followUp.close("voice mode stopped");' \
  'replySpoken = false;' \
  'function bargeIn(ctx: ExtensionContext, { keepUtterance = false }' \
  'const played = speaking !== null || replySpoken || followUp.isOpen();' \
  'if (!played && !keepUtterance) return;' \
  'function handleStop(ctx: ExtensionContext, { keepUtterance = false }' \
  'handleStop(ctx, { keepUtterance });' \
  'if (keepUtterance) stopPlayback();' \
  'function stopPlayback(): number {' \
  'const gen = stopPlayback();' \
  'if (wakeBargeIn.partial(msg.text, wakePhrases())) bargeIn(ctx, { keepUtterance: true });' \
  'const resumed = wakeBargeIn.final(text, wakePhrases());' \
  'if (resumed.action === "stop") bargeIn(ctx);' \
  'void deliverSpoken(`${MIC_PREFIX}${resumed.request}`, ctx);' \
  'wakeBargeIn.clear();' \
  'turnInterrupted = true;' \
  'turnInterrupted = false;' \
  'if (!streamedTurn && !turnInterrupted) {'; do
  grep -Fq "$needle" "$indexTs" || {
    echo "ERROR: extensions/patches/picrophone/50-index-follow-up.sh: the picrophone follow-up window patch did not apply ('$needle' absent)." >&2
    echo "       The extension source changed (version bump?); re-verify the substituteInPlace needles against the new index.ts." >&2
    exit 1
  }
done

[ "$(grep -Fc 'openFollowUp();' "$indexTs")" = 2 ] || {
  echo "ERROR: extensions/patches/picrophone/50-index-follow-up.sh: index.ts does not arm the follow-up window at both reply outcomes." >&2
  exit 1
}
[ "$(grep -Fc 'followUp.close(' "$indexTs")" = 3 ] || {
  echo "ERROR: extensions/patches/picrophone/50-index-follow-up.sh: index.ts does not close the follow-up window on a new turn, a barge-in and voice off." >&2
  exit 1
}
[ "$(grep -Fc 'wakeBargeIn.clear();' "$indexTs")" = 4 ] || {
  echo "ERROR: extensions/patches/picrophone/50-index-follow-up.sh: index.ts does not drop a pending wake phrase on a flushing barge-in, a mute, a voice stop and a new turn." >&2
  exit 1
}

# The three barge-ins are the wake phrase alone and the stop word on a partial and
# on a final transcript; the wake phrase plus a request submits instead, and the
# partial's own barge-in keeps the utterance, so neither speaks the request.
[ "$(grep -Fc 'bargeIn(ctx);' "$indexTs")" = 3 ] || {
  echo "ERROR: extensions/patches/picrophone/50-index-follow-up.sh: index.ts does not route the wake phrase alone and both stop-word transcripts through the barge-in." >&2
  exit 1
}
[ "$(grep -Fc 'handleStop(ctx);' "$indexTs")" = 1 ] || {
  echo "ERROR: extensions/patches/picrophone/50-index-follow-up.sh: index.ts calls handleStop outside the wake-phrase-plus-request branch." >&2
  exit 1
}
! grep -Fq 'const interruption = detectWake(' "$indexTs" || {
  echo "ERROR: extensions/patches/picrophone/50-index-follow-up.sh: index.ts still decides the wake phrase during playback on its own." >&2
  exit 1
}
! grep -Fq 'detectWake(text, wakePhrases(), "anywhere")' "$indexTs" || {
  echo "ERROR: extensions/patches/picrophone/50-index-follow-up.sh: index.ts still reads the wake phrase during playback itself." >&2
  exit 1
}

stop_line=$(grep -n 'if (muted ? containsStopWord(msg.text) : isStopWord(msg.text)) {' "$indexTs" | head -1 | cut -d: -f1)
partial_line=$(grep -n 'if (wakeBargeIn.partial(msg.text, wakePhrases()))' "$indexTs" | head -1 | cut -d: -f1)
resume_line=$(grep -n 'const resumed = wakeBargeIn.final(' "$indexTs" | head -1 | cut -d: -f1)
wake_alone_line=$(grep -n 'if (resumed.action === "stop") bargeIn(ctx);' "$indexTs" | head -1 | cut -d: -f1)
request_line=$(grep -n 'void deliverSpoken(`${MIC_PREFIX}${resumed.request}`, ctx);' "$indexTs" | head -1 | cut -d: -f1)
[ -n "$stop_line" ] && [ -n "$partial_line" ] && [ -n "$resume_line" ] &&
  [ -n "$wake_alone_line" ] && [ -n "$request_line" ] || {
  echo "ERROR: extensions/patches/picrophone/50-index-follow-up.sh: index.ts no longer decides the barge-in, the utterance and the wake phrase alone in one place." >&2
  exit 1
}
[ "$stop_line" -lt "$partial_line" ] || {
  echo "ERROR: extensions/patches/picrophone/50-index-follow-up.sh: the wake-phrase barge-in runs before the stop word." >&2
  exit 1
}
[ "$partial_line" -lt "$resume_line" ] || {
  echo "ERROR: extensions/patches/picrophone/50-index-follow-up.sh: index.ts resumes the utterance before a partial could barge in on its phrase." >&2
  exit 1
}
[ "$wake_alone_line" -lt "$request_line" ] || {
  echo "ERROR: extensions/patches/picrophone/50-index-follow-up.sh: the wake phrase alone does not stop the reply before the request that follows it is submitted." >&2
  exit 1
}
