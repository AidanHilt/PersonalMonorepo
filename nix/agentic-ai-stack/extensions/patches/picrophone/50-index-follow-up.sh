#!/usr/bin/env bash
cp "$PICROPHONE_FOLLOW_UP_WINDOW" "$macDir/follow-up-window.mjs"

substituteInPlace "$indexTs" \
  --replace $'import { ACK_DELAY_MS, createAcknowledgment } from "./voice/native/ack-timer.mjs";' \
  $'import { ACK_DELAY_MS, createAcknowledgment } from "./voice/native/ack-timer.mjs";\nimport { FOLLOW_UP_WINDOW_MS, createFollowUpWindow } from "./voice/native/follow-up-window.mjs";'

substituteInPlace "$indexTs" \
  --replace $'\tlet ack: { start: () => void; cancel: (reason: string) => void } | null = null;' \
  $'\tlet ack: { start: () => void; cancel: (reason: string) => void } | null = null;\n\n\t// Ordinary speech needs no wake phrase for one minute after a reply\'s\n\t// playback finished (see follow-up-window.mjs), and every completed reply\n\t// restarts that minute.\n\tconst followUp = createFollowUpWindow({ windowMs: FOLLOW_UP_WINDOW_MS });\n\tlet replySpoken = false;\n\n\tfunction openFollowUp() {\n\t\tif (!replySpoken) return;\n\t\tfollowUp.arm();\n\t}'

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
  $'\t\tgenerating = true;\n\t\tstreamedTurn = false;\n\t\treplySpoken = false;\n\t\tfollowUp.close("the next turn started");'

substituteInPlace "$indexTs" \
  --replace $'\t\tstopAcknowledgment("speech was interrupted");\n\t\tif (!ctx.isIdle()) ctx.abort();' \
  $'\t\tstopAcknowledgment("speech was interrupted");\n\t\tfollowUp.close("speech was interrupted");\n\t\tif (!ctx.isIdle()) ctx.abort();'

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
  'replySpoken = false;'; do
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
