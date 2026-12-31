#!/usr/bin/env bash
# picrophone: voice/rate config, wake phrases, acknowledgment.
#
# The three modules are wake-phrases.mjs, voice-config.mjs and ack-timer.mjs
# beside this fragment (each run by its own check); index.ts gets the wiring
# edits below, and nothing here changes what is logged.
cp "$PICROPHONE_WAKE_PHRASES" "$macDir/wake-phrases.mjs"
cp "$PICROPHONE_VOICE_CONFIG" "$macDir/voice-config.mjs"
cp "$PICROPHONE_ACK_TIMER" "$macDir/ack-timer.mjs"

substituteInPlace "$indexTs" \
  --replace $'import { registry, isError } from "./voice/registry";' \
  $'import { registry, isError } from "./voice/registry";\nimport { ACK_DELAY_MS, createAcknowledgment } from "./voice/native/ack-timer.mjs";\nimport { DEFAULT_WAKE_PHRASES, detectWake, parseWakeArgument } from "./voice/native/wake-phrases.mjs";\nimport {\n\tDEFAULT_TTS_RATE,\n\tDEFAULT_TTS_VOICE,\n\tTTS_RATE_MAX,\n\tTTS_RATE_MIN,\n\tdescribeVoiceSettings,\n\tresolveVoiceSettings,\n} from "./voice/native/voice-config.mjs";'

# `tts.system` (voice + rate) and `wake` (phrases) join the on-disk shape as
# optional sections, so a file written before they existed stays valid.
substituteInPlace "$indexTs" \
  --replace $'\t\tqwen: Type.Object({ voice: StringEnum(QWEN_SPEAKERS) }),\n\t}),\n});' \
  $'\t\tqwen: Type.Object({ voice: StringEnum(QWEN_SPEAKERS) }),\n\t\tsystem: Type.Optional(\n\t\t\tType.Object({\n\t\t\t\tvoice: Type.Optional(Type.String({ minLength: 1, maxLength: 64 })),\n\t\t\t\trate: Type.Optional(Type.Number({ minimum: TTS_RATE_MIN, maximum: TTS_RATE_MAX })),\n\t\t\t}),\n\t\t),\n\t}),\n\twake: Type.Optional(\n\t\tType.Object({\n\t\t\tphrases: Type.Optional(\n\t\t\t\tType.Array(Type.String({ minLength: 1, maxLength: 40 }), { minItems: 1, maxItems: 4 }),\n\t\t\t),\n\t\t}),\n\t),\n});'

# The documented file a first run seeds carries the new sections.
substituteInPlace "$indexTs" \
  --replace $'\ttts: { engine: "av", qwen: { voice: DEFAULT_QWEN_VOICE as QwenVoice } },\n};' \
  $'\ttts: {\n\t\tengine: "av",\n\t\tsystem: { voice: DEFAULT_TTS_VOICE, rate: DEFAULT_TTS_RATE },\n\t\tqwen: { voice: DEFAULT_QWEN_VOICE as QwenVoice },\n\t},\n\twake: { phrases: DEFAULT_WAKE_PHRASES.slice() },\n};'

# Upstream's looping hum gives way to one spoken acknowledgment per turn, and
# the wake phrases and system voice settings are resolved where the utterance
# and the playback are decided.
substituteInPlace "$indexTs" \
  --replace $'\t// Hum (thinking sound).\n\tlet humming: { kill: () => void } | null = null;' \
  $'\t// One spoken acknowledgment per thinking turn (see ack-timer.mjs): the timer\n\t// fires only when no reply has started speaking within ACK_DELAY_MS, which is\n\t// what upstream\'s looping hum used to cover.\n\tlet ack: { start: () => void; cancel: (reason: string) => void } | null = null;\n\n\t// Spoken wake phrases: `/wake` overrides them for this session, and otherwise\n\t// picrophone.json\'s `wake.phrases` are re-read per utterance so an edit\n\t// applies without restarting voice mode.\n\tlet wakeOverride: string[] | null = null;\n\tfunction wakePhrases(): string[] {\n\t\treturn wakeOverride ?? resolveVoiceSettings(readConfig().config).wakePhrases;\n\t}\n\n\t// The system engine\'s voice and rate, from picrophone.json\'s `tts.system`;\n\t// an unset voice is the stack\'s own default, never the engine\'s pick.\n\tfunction systemSpeak(): { voiceId: string; rate: number } {\n\t\tconst settings = resolveVoiceSettings(cfg);\n\t\treturn { voiceId: settings.voice, rate: settings.rate };\n\t}'

substituteInPlace "$indexTs" \
  --replace $'\tfunction stopHum() {\n\t\thumming?.kill();\n\t\thumming = null;\n\t}' \
  $'\tfunction stopAcknowledgment(reason: string) {\n\t\tack?.cancel(reason);\n\t\tack = null;\n\t}\n\n\t// Start this turn\'s acknowledgment timer, dropping a previous turn\'s pending\n\t// one. The phrase is spoken through the reply queue, so two sounds never\n\t// overlap and a barge-in cancels it like any other playback.\n\tfunction startAcknowledgment(ctx: ExtensionContext) {\n\t\tstopAcknowledgment("the turn restarted");\n\t\tconst next = createAcknowledgment({\n\t\t\tdelayMs: ACK_DELAY_MS,\n\t\t\trandom: Math.random,\n\t\t\tacknowledge: (phrase) => enqueueSpeak(phrase, ctx),\n\t\t});\n\t\tack = next;\n\t\tnext.start();\n\t}'

# A reply that speaks first is its own acknowledgment.
substituteInPlace "$indexTs" \
  --replace $'\t\tif (!spoken) return;\n\t\tspeakQueue.push(spoken);' \
  $'\t\tif (!spoken) return;\n\t\tstopAcknowledgment("the reply started speaking");\n\t\tspeakQueue.push(spoken);'

substituteInPlace "$indexTs" \
  --replace $'\t\tstopHum(); // reading aloud takes over from the thinking sound' \
  $'\t\tstopAcknowledgment("the reply started speaking");'
substituteInPlace "$indexTs" \
  --replace $'\t\tclearSpeakQueue();\n\t\tstopHum();' \
  $'\t\tclearSpeakQueue();\n\t\tstopAcknowledgment("speech was interrupted");'
substituteInPlace "$indexTs" \
  --replace $'\t\tstopHum();\n\t\tclearSpeakQueue();' \
  $'\t\tstopAcknowledgment("voice mode stopped");\n\t\tclearSpeakQueue();'
substituteInPlace "$indexTs" \
  --replace $'\t\tif (!humming) humming = cues?.hum() ?? null;' \
  $'\t\tstartAcknowledgment(ctx);'
substituteInPlace "$indexTs" \
  --replace $'\t\t\tstopHum();' \
  $'\t\t\tstopAcknowledgment("the turn ended");'

# Silence while our own audio plays is our echo, so only a wake phrase
# interrupts it; the words after the phrase become the new utterance.
substituteInPlace "$indexTs" \
  --replace $'\t\t\t\tif (muted) break; // our own TTS echo — never mute or send from it' \
  $'\t\t\t\tif (muted) {\n\t\t\t\t\tconst interruption = detectWake(text, wakePhrases(), "anywhere");\n\t\t\t\t\tif (!interruption.heard || !interruption.rest) break;\n\t\t\t\t\thandleStop(ctx);\n\t\t\t\t\tvoid deliverSpoken(`${MIC_PREFIX}${interruption.rest}`, ctx);\n\t\t\t\t\tbreak;\n\t\t\t\t}'

# A fresh utterance has to open with a wake phrase; what follows it is the
# request, word for word.
substituteInPlace "$indexTs" \
  --replace $'\t\t\t\tvoid deliverSpoken(`${MIC_PREFIX}${text}`, ctx);' \
  $'\t\t\t\tconst wake = detectWake(text, wakePhrases(), "start");\n\t\t\t\tif (!wake.heard) break;\n\t\t\t\tif (!wake.rest) {\n\t\t\t\t\t// The phrase alone is not a request: acknowledge it and keep listening.\n\t\t\t\t\tplayChime("blip");\n\t\t\t\t\tbreak;\n\t\t\t\t}\n\t\t\t\tvoid deliverSpoken(`${MIC_PREFIX}${wake.rest}`, ctx);'

# Session-changeable wake phrases, without leaving voice mode.
substituteInPlace "$indexTs" \
  --replace $'\t// Toggle mic mute without leaving voice mode (same effect as saying\n\t// "mute"/"unmute"). No-op unless voice mode is on.\n\tpi.registerCommand("mute", {' \
  $'\t// Show or set the spoken wake phrases. `/wake reset` drops the session\n\t// override and goes back to picrophone.json.\n\tpi.registerCommand("wake", {\n\t\tdescription: "Show or set the spoken wake phrases (default: jarvis).",\n\t\thandler: async (args, ctx) => {\n\t\t\tconst arg = (args || "").trim();\n\t\t\tif (!arg) {\n\t\t\t\tctx.ui.notify("Wake phrases: " + wakePhrases().join(", ") + ".", "info");\n\t\t\t\treturn;\n\t\t\t}\n\t\t\tif (arg === "reset") {\n\t\t\t\twakeOverride = null;\n\t\t\t\tctx.ui.notify("Wake phrases: " + wakePhrases().join(", ") + ".", "info");\n\t\t\t\treturn;\n\t\t\t}\n\t\t\tconst parsed = parseWakeArgument(arg);\n\t\t\tif (!parsed.ok) {\n\t\t\t\tctx.ui.notify("picrophone: " + parsed.error, "error");\n\t\t\t\treturn;\n\t\t\t}\n\t\t\twakeOverride = parsed.phrases;\n\t\t\tctx.ui.notify("Wake phrases: " + parsed.phrases.join(", ") + ".", "info");\n\t\t},\n\t});\n\n\t// Toggle mic mute without leaving voice mode (same effect as saying\n\t// "mute"/"unmute"). No-op unless voice mode is on.\n\tpi.registerCommand("mute", {'

# The system engine speaks with the configured voice and rate.
substituteInPlace "$indexTs" \
  --replace $'\t\t\t: prov.speak(text, { engine: cfg.tts.engine, warn });' \
  $'\t\t\t: prov.speak(text, { engine: cfg.tts.engine, ...systemSpeak(), warn });'

# Turning voice on states what it will listen for and speak with, so the wake
# phrase and the voice are discoverable without the config file.
substituteInPlace "$indexTs" \
  --replace $'\t\t\tctx.ui.notify("Voice on — speak, sends on pause.", "info");' \
  $'\t\t\tctx.ui.notify(\n\t\t\t\t\t"Voice on — say the wake phrase, then your request. " +\n\t\t\t\t\t\tdescribeVoiceSettings(resolveVoiceSettings(cfg), cfg.tts.engine),\n\t\t\t\t\t"info",\n\t\t\t\t);'

for needle in \
  'from "./voice/native/ack-timer.mjs"' \
  'from "./voice/native/wake-phrases.mjs"' \
  'from "./voice/native/voice-config.mjs"' \
  'startAcknowledgment(ctx);' \
  'stopAcknowledgment("speech was interrupted");' \
  'stopAcknowledgment("the reply started speaking");' \
  'stopAcknowledgment("the turn ended");' \
  'stopAcknowledgment("voice mode stopped");' \
  'detectWake(text, wakePhrases(), "start")' \
  'detectWake(text, wakePhrases(), "anywhere")' \
  'pi.registerCommand("wake", {' \
  '...systemSpeak(), warn' \
  'describeVoiceSettings(resolveVoiceSettings(cfg), cfg.tts.engine)' \
  'voiceId: settings.voice, rate: settings.rate' \
  'DEFAULT_TTS_VOICE,' \
  'system: { voice: DEFAULT_TTS_VOICE, rate: DEFAULT_TTS_RATE }' \
  'wake: { phrases: DEFAULT_WAKE_PHRASES.slice() }'; do
  grep -Fq "$needle" "$indexTs" || {
    echo "ERROR: extensions/patches/picrophone/patch-index-voice.sh: the picrophone voice-settings patch did not apply ('$needle' absent)." >&2
    echo "       The extension source changed (version bump?); re-verify the substituteInPlace needles against the new index.ts." >&2
    exit 1
  }
done

# Nothing starts or stops a hum.
! grep -Fq 'cues?.hum()' "$indexTs" || {
  echo "ERROR: extensions/patches/picrophone/patch-index-voice.sh: index.ts still starts the hum." >&2
  exit 1
}
! grep -Fq 'humming' "$indexTs" || {
  echo "ERROR: extensions/patches/picrophone/patch-index-voice.sh: index.ts still tracks the hum." >&2
  exit 1
}

# The rate and the voice reach the helper, and never a local process.
grep -Fq 'rate: opts.rate,' "$macTs" || {
  echo "ERROR: extensions/patches/picrophone/patch-index-voice.sh: mac.ts does not hand the rate to the helper." >&2
  exit 1
}
grep -Fq 'rate?: number;' "$protocolTs" || {
  echo "ERROR: extensions/patches/picrophone/patch-index-voice.sh: SpeakOptions still has no rate." >&2
  exit 1
}
grep -Fq 'rate: opts.rate, warn: opts.warn' "$systemTs" || {
  echo "ERROR: extensions/patches/picrophone/patch-index-voice.sh: system.ts does not pass the rate to speak()." >&2
  exit 1
}
