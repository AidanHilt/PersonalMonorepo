#!/usr/bin/env bash
cp "$PICROPHONE_FOLLOW_UP_WINDOW" "$macDir/follow-up-window.mjs"

substituteInPlace "$indexTs" \
  --replace $'import { ACK_DELAY_MS, createAcknowledgment } from "./voice/native/ack-timer.mjs";' \
  $'import { ACK_DELAY_MS, createAcknowledgment } from "./voice/native/ack-timer.mjs";\nimport { FOLLOW_UP_WINDOW_MS, createFollowUpWindow } from "./voice/native/follow-up-window.mjs";'

substituteInPlace "$indexTs" \
  --replace $'\tlet ack: { start: () => void; cancel: (reason: string) => void } | null = null;' \
  $'\tlet ack: { start: () => void; cancel: (reason: string) => void } | null = null;\n\n\t// Ordinary speech needs no wake phrase for one minute after a reply\'s\n\t// playback finished (see follow-up-window.mjs), and every completed reply\n\t// restarts that minute.\n\tconst followUp = createFollowUpWindow({ windowMs: FOLLOW_UP_WINDOW_MS });\n\tlet replySpoken = false;\n\t// Set by every interruption of our own turn, so the abort\'s agent_end does not\n\t// read the cut-short reply back aloud.\n\tlet turnInterrupted = false;\n\n\tfunction openFollowUp() {\n\t\tif (!replySpoken) return;\n\t\tfollowUp.arm();\n\t}\n\n\t// A barge-in that cuts our own playback short hands the turn back the way a\n\t// finished reply does, so the request that follows needs no wake phrase. This\n\t// is the second arm point beside a finished reply, and it renews rather than\n\t// revokes a window that is already open. A stop with nothing of ours playing\n\t// and no window open is an ordinary interrupt.\n\tfunction bargeIn(ctx: ExtensionContext) {\n\t\tconst played = speaking !== null || replySpoken || followUp.isOpen();\n\t\thandleStop(ctx);\n\t\tif (!played) return;\n\t\tfollowUp.arm();\n\t}'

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
  $'\t\tgenerating = true;\n\t\tstreamedTurn = false;\n\t\treplySpoken = false;\n\t\tturnInterrupted = false;\n\t\tfollowUp.close("the next turn started");'

# The agent_end fallback speaks the whole assistant message when streaming
# delivered nothing; after an interruption that message is the reply the user
# just cut short.
substituteInPlace "$indexTs" \
  --replace $'\t\tif (!streamedTurn) {' \
  $'\t\tif (!streamedTurn && !turnInterrupted) {'

substituteInPlace "$indexTs" \
  --replace $'\t\tstopAcknowledgment("speech was interrupted");\n\t\tif (!ctx.isIdle()) ctx.abort();' \
  $'\t\tstopAcknowledgment("speech was interrupted");\n\t\tturnInterrupted = true;\n\t\tfollowUp.close("speech was interrupted");\n\t\tif (!ctx.isIdle()) ctx.abort();'

# A stop word, spoken or transcribed during our own playback, is a barge-in: it
# hands the turn back with the follow-up window open, like the wake phrase alone
# below. Outside playback it stays an ordinary interrupt.
substituteInPlace "$indexTs" \
  --replace $'\t\t\t\tconst muted = inputMuted();\n\t\t\t\tif (muted ? containsStopWord(msg.text) : isStopWord(msg.text)) {\n\t\t\t\t\thandleStop(ctx);' \
  $'\t\t\t\tconst muted = inputMuted();\n\t\t\t\tif (muted ? containsStopWord(msg.text) : isStopWord(msg.text)) {\n\t\t\t\t\tbargeIn(ctx);'

substituteInPlace "$indexTs" \
  --replace $'\t\t\t\t// Stop/barge-in works even during our own speech (loose match).\n\t\t\t\tif (muted ? containsStopWord(text) : isStopWord(text)) {\n\t\t\t\t\thandleStop(ctx);' \
  $'\t\t\t\t// Stop/barge-in works even during our own speech (loose match).\n\t\t\t\tif (muted ? containsStopWord(text) : isStopWord(text)) {\n\t\t\t\t\tbargeIn(ctx);'

# The wake phrase alone is the shortest barge-in: it stops the reply and aborts
# the turn without submitting anything, then leaves the follow-up window open so
# the request that follows needs no phrase of its own.
substituteInPlace "$indexTs" \
  --replace $'\t\t\t\t\tif (!interruption.heard || !interruption.rest) break;' \
  $'\t\t\t\t\tif (!interruption.heard) break;\n\t\t\t\t\tif (!interruption.rest) {\n\t\t\t\t\t\tbargeIn(ctx);\n\t\t\t\t\t\tbreak;\n\t\t\t\t\t}'

substituteInPlace "$indexTs" \
  --replace $'\t\tstopAcknowledgment("voice mode stopped");\n\t\tclearSpeakQueue();' \
  $'\t\tstopAcknowledgment("voice mode stopped");\n\t\tfollowUp.close("voice mode stopped");\n\t\tclearSpeakQueue();'

substituteInPlace "$indexTs" \
  --replace $'\t\t\t\tif (!wake.heard) break;' \
  $'\t\t\t\tif (!wake.heard) {\n\t\t\t\t\tif (!followUp.isOpen()) break;\n\t\t\t\t\tvoid deliverSpoken(`${MIC_PREFIX}${text}`, ctx);\n\t\t\t\t\tbreak;\n\t\t\t\t}'

for needle in \
  'from "./voice/native/follow-up-window.mjs"' \
  'createFollowUpWindow({ windowMs: FOLLOW_UP_WINDOW_MS })' \
  'if (kind === "reply") replySpoken = true;' \
  'enqueueSpeak(phrase, ctx, "acknowledgment")' \
  'if (!followUp.isOpen()) break;' \
  'followUp.close("the next turn started");' \
  'followUp.close("speech was interrupted");' \
  'followUp.close("voice mode stopped");' \
  'replySpoken = false;' \
  'function bargeIn(ctx: ExtensionContext) {' \
  'const played = speaking !== null || replySpoken || followUp.isOpen();' \
  'if (!interruption.rest) {' \
  'bargeIn(ctx);' \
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

# The three barge-ins are the wake phrase alone and the stop word on a partial and
# on a final transcript; the wake phrase plus a request submits instead.
[ "$(grep -Fc 'bargeIn(ctx);' "$indexTs")" = 3 ] || {
  echo "ERROR: extensions/patches/picrophone/50-index-follow-up.sh: index.ts does not route the wake phrase alone and both stop-word transcripts through the barge-in." >&2
  exit 1
}
[ "$(grep -Fc 'handleStop(ctx);' "$indexTs")" = 2 ] || {
  echo "ERROR: extensions/patches/picrophone/50-index-follow-up.sh: index.ts calls handleStop outside the barge-in and the wake-phrase-plus-request branch." >&2
  exit 1
}
! grep -Fq 'if (!interruption.heard || !interruption.rest) break;' "$indexTs" || {
  echo "ERROR: extensions/patches/picrophone/50-index-follow-up.sh: index.ts still ignores the wake phrase spoken on its own during playback." >&2
  exit 1
}

wake_alone_line=$(grep -n 'if (!interruption.rest) {' "$indexTs" | head -1 | cut -d: -f1)
last_barge_line=$(grep -n 'bargeIn(ctx);' "$indexTs" | tail -1 | cut -d: -f1)
if [ -z "$wake_alone_line" ] || [ -z "$last_barge_line" ] ||
  [ "$wake_alone_line" -ge "$last_barge_line" ]; then
  echo "ERROR: extensions/patches/picrophone/50-index-follow-up.sh: the wake phrase alone does not reach the barge-in." >&2
  exit 1
fi
