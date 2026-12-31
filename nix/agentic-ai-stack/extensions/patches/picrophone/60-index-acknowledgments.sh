#!/usr/bin/env bash
cp "$PICROPHONE_ACKNOWLEDGMENTS" "$macDir/acknowledgments.mjs"

substituteInPlace "$indexTs" \
  --replace $'import { ACK_DELAY_MS, createAcknowledgment } from "./voice/native/ack-timer.mjs";\nimport { FOLLOW_UP_WINDOW_MS, createFollowUpWindow } from "./voice/native/follow-up-window.mjs";' \
  $'import { ACK_DELAY_MS, ACK_PHRASES, createAcknowledgment } from "./voice/native/ack-timer.mjs";\nimport { createAcknowledgments, describeMessage } from "./voice/native/acknowledgments.mjs";\nimport { FOLLOW_UP_WINDOW_MS, createFollowUpWindow } from "./voice/native/follow-up-window.mjs";'

substituteInPlace "$indexTs" \
  --replace $'\tlet ack: { start: () => void; cancel: (reason: string) => void } | null = null;' \
  $'\tlet ack: {\n\t\tstart: () => void;\n\t\tcancel: (reason: string) => void;\n\t\tnotice: (phrases: string[]) => void;\n\t} | null = null;'

substituteInPlace "$indexTs" \
  --replace $'\t// Spoken wake phrases: `/wake` overrides them for this session, and otherwise' \
  $'\t// The acknowledgment phrase pools, from the shipped acknowledgments.yaml beside\n\t// this module with an optional per-persona copy layered over it. Both files are\n\t// re-read per message, so an edit applies to the next acknowledgment.\n\tconst acknowledgments = createAcknowledgments({\n\t\toverridePath: join(\n\t\t\tprocess.env.PI_CODING_AGENT_DIR ?? join(homedir(), CONFIG_DIR_NAME, "agent"),\n\t\t\t"acknowledgments.yaml",\n\t\t),\n\t\tlastResort: ACK_PHRASES,\n\t});\n\tlet lastIncoming: unknown = null;\n\tlet lastAcknowledgmentProblem: string | null = null;\n\n\t// A phrase file that cannot be used is reported once per distinct problem,\n\t// never with the incoming message or the phrases themselves.\n\tfunction acknowledgmentPhrases(ctx: ExtensionContext): string[] {\n\t\tconst resolved = acknowledgments.resolve(lastIncoming);\n\t\tif (resolved.problem !== lastAcknowledgmentProblem) {\n\t\t\tif (resolved.problem) ctx.ui.notify("picrophone: " + resolved.problem, "warning");\n\t\t\tlastAcknowledgmentProblem = resolved.problem;\n\t\t}\n\t\treturn resolved.phrases;\n\t}\n\n\t// Spoken wake phrases: `/wake` overrides them for this session, and otherwise'

substituteInPlace "$indexTs" \
  --replace $'\t\t\tdelayMs: ACK_DELAY_MS,' \
  $'\t\t\tdelayMs: ACK_DELAY_MS,\n\t\t\tphrases: acknowledgmentPhrases(ctx),'

substituteInPlace "$indexTs" \
  --replace $'\t// Stream read-aloud: as assistant text arrives, flush complete sentences into' \
  $'\t// An incoming message retargets a pending acknowledgment\'s pool -- what is\n\t// being acknowledged is the message now waiting -- and a message that arrives\n\t// after the acknowledgment spoke starts no second one.\n\tpi.on("message_start", async (event, ctx) => {\n\t\tif (!voiceOn()) return;\n\t\tif (describeMessage(event.message) === null) return;\n\t\tlastIncoming = event.message;\n\t\tack?.notice(acknowledgmentPhrases(ctx));\n\t});\n\n\t// Stream read-aloud: as assistant text arrives, flush complete sentences into'

for needle in \
  'from "./voice/native/acknowledgments.mjs"' \
  'createAcknowledgments({' \
  'lastResort: ACK_PHRASES' \
  'process.env.PI_CODING_AGENT_DIR' \
  'acknowledgments.resolve(lastIncoming)' \
  'phrases: acknowledgmentPhrases(ctx)' \
  'pi.on("message_start", async (event, ctx) => {' \
  'if (describeMessage(event.message) === null) return;' \
  'ack?.notice(acknowledgmentPhrases(ctx));' \
  'notice: (phrases: string[]) => void;'; do
  grep -Fq "$needle" "$indexTs" || {
    echo "ERROR: extensions/patches/picrophone/60-index-acknowledgments.sh: the acknowledgment-pool patch did not apply ('$needle' absent)." >&2
    echo "       The extension source changed (version bump?); re-verify the substituteInPlace needles against the new index.ts." >&2
    exit 1
  }
done

[ -f "$macDir/acknowledgments.mjs" ] || {
  echo "ERROR: extensions/patches/picrophone/60-index-acknowledgments.sh: acknowledgments.mjs was not written beside mac.ts." >&2
  exit 1
}
