#!/usr/bin/env bash
# picrophone: playback diagnostics for the tts child, and speak() through the
# host helper.
#
# The playback belongs to the host helper (see tts-playback.mjs and the
# tts-playback patch below); what stays in mac.ts is the outcome reporting,
# one warning per failed utterance. The two modules are tts-diagnostics.mjs and
# tts-playback.mjs beside this fragment, and the warning travels back through
# the TTS provider that started the utterance (SpeakOptions.warn) to Pi's UI.
cp "$PICROPHONE_TTS_DIAGNOSTICS" "$macDir/tts-diagnostics.mjs"

substituteInPlace "$macTs" \
  --replace $'from "../protocol";' \
  $'from "../protocol";\nimport { createTtsRun, redactSpokenText } from "./tts-diagnostics.mjs";\nimport { requestTtsPlayback } from "./tts-playback.mjs";'

# SpeakOptions carries the warn sink and the speaking rate, so speak() can
# report and the system engine can be paced.
substituteInPlace "$macTs" \
  --replace $'export function speak(text: string, opts: { engine?: string; voiceId?: string } = {}): SpeakHandle {' \
  $'export function speak(text: string, opts: { engine?: string; voiceId?: string; rate?: number; warn?: (message: string) => void } = {}): SpeakHandle {'

# ---- picrophone: speak() goes through the host helper ----------------
# The sandbox cannot run the synth, so the argv build-up and the local child are
# replaced by one authenticated request to the helper, which runs the pinned
# binary as the invoking user. The module is tts-playback.mjs beside this
# fragment (run by the `picrophone-tts-playback` check).
cp "$PICROPHONE_TTS_PLAYBACK" "$macDir/tts-playback.mjs"

# The local command line goes first: `args` is what the two pushes below fill
# in, and the request that replaces it needs neither. They are matched as one
# contiguous block because startStt() launches Picrophone.app with the same
# `--engine` push, one level deeper, which a single-line needle would strip
# from the STT launch as well.
substituteInPlace "$macTs" \
  --replace $'\tconst args = ["tts"];\n\tif (opts.engine) args.push("--engine", opts.engine);\n\tif (opts.voiceId) args.push("--voice", opts.voiceId);' \
  $'\t// The text, the engine and the voice travel to the host helper, never to\n\t// a local child: nothing in the sandbox can run the synth.'

substituteInPlace "$macTs" \
  --replace $'\tconst child = spawn(BIN, args, { stdio: ["pipe", "ignore", "ignore"] });' \
  $'\tconst child = requestTtsPlayback({\n\t\ttext,\n\t\tengine: opts.engine,\n\t\tvoiceId: opts.voiceId,\n\t\trate: opts.rate,\n\t\tlog,\n\t});'

# One diagnostics run per utterance, bounded by the existing safety timer.
substituteInPlace "$macTs" \
  --replace $'\tconst safetyMs = Math.min(120_000, Math.max(15_000, text.length * 250));' \
  $'\tconst safetyMs = Math.min(120_000, Math.max(15_000, text.length * 250));\n\tconst tts = createTtsRun({\n\t\ttimeoutMs: safetyMs,\n\t\tengine: opts.engine,\n\t\twarn: opts.warn,\n\t\tlog,\n\t\tredact: redactSpokenText(text),\n\t});\n\ttts.track(child);'

# The safety timer is a timeout, not a playback that ended: report it before
# the SIGKILL whose close event would otherwise be reported instead.
substituteInPlace "$macTs" \
  --replace $'\t\t\t\tchild.kill("SIGKILL");' \
  $'\t\t\t\ttts.timedOut();\n\t\t\t\tchild.kill("SIGKILL");'

# The child's outcome comes from `close`, so stderr has been drained and its
# tail is quotable. `exit` still resolves the handle, as it always did.
substituteInPlace "$macTs" \
  --replace $'\t\tchild.on("close", finish);' \
  $'\t\tchild.on("close", (code, signal) => {\n\t\t\ttts.exited(code, signal);\n\t\t\tfinish();\n\t\t});'

substituteInPlace "$macTs" \
  --replace $'\t\tchild.on("error", finish);' \
  $'\t\tchild.on("error", (e) => {\n\t\t\ttts.spawnFailed(e);\n\t\t\tfinish();\n\t\t});'

# kill() is barge-in or voice-off, never a failure.
substituteInPlace "$macTs" \
  --replace $'\t\t\t\tchild.kill("SIGTERM");' \
  $'\t\t\t\ttts.stopped();\n\t\t\t\tchild.kill("SIGTERM");'

# Every caller of speak() has to carry the sink: the interface field, the two
# providers that wrap it, and index.ts, which alone holds the UI.
protocolTs="$out/node_modules/picrophone/extension/voice/protocol.ts"
substituteInPlace "$protocolTs" \
  --replace $'\tengine?: string;' \
  $'\tengine?: string;\n\t/**\n\t * Speaking rate as a multiple of the engine\'s own default (1.0).\n\t * The macOS system provider passes it to the host helper, which translates it\n\t * into the units picrophone\'s --rate takes for that engine: an absolute\n\t * AVSpeechUtterance rate for av (0.5 by default, clamped to 0..1), whole words\n\t * per minute for say (175 by default). qwen has no rate control, so a rate is\n\t * never claimed for it.\n\t */\n\trate?: number;\n\t/**\n\t * Sink for the single warning a failed playback produces: a nonzero exit,\n\t * an unexpected signal, a spawn failure or a timeout. Omitted by callers\n\t * that cannot report one.\n\t */\n\twarn?: (message: string) => void;'

systemTs="$out/node_modules/picrophone/extension/voice/tts/system.ts"
substituteInPlace "$systemTs" \
  --replace $'\t\treturn speak(text, { engine, voiceId: opts.voiceId });' \
  $'\t\treturn speak(text, { engine, voiceId: opts.voiceId, rate: opts.rate, warn: opts.warn });'

qwenTs="$out/node_modules/picrophone/extension/voice/tts/qwen.ts"
substituteInPlace "$qwenTs" \
  --replace $'\t\treturn speak(text, { engine: "qwen", voiceId: opts.voiceId || DEFAULT_QWEN_VOICE });' \
  $'\t\treturn speak(text, { engine: "qwen", voiceId: opts.voiceId || DEFAULT_QWEN_VOICE, warn: opts.warn });'

indexTs="$out/node_modules/picrophone/extension/index.ts"
substituteInPlace "$indexTs" \
  --replace $'\t\tconst prov = registry.tts.get(id);' \
  $'\t\tconst warn = (message: string) => ctx.ui.notify("picrophone: " + message, "error");\n\t\tconst prov = registry.tts.get(id);'
substituteInPlace "$indexTs" \
  --replace $'\t\t\t? prov.speak(text, { voiceId: cfg.tts.qwen.voice })' \
  $'\t\t\t? prov.speak(text, { voiceId: cfg.tts.qwen.voice, warn })'
substituteInPlace "$indexTs" \
  --replace $'\t\t\t: prov.speak(text, { engine: cfg.tts.engine });' \
  $'\t\t\t: prov.speak(text, { engine: cfg.tts.engine, warn });'

# Fail loudly on any drift, above all a version bump that rewrote speak().
for needle in \
  'from "./tts-diagnostics.mjs"' \
  'from "./tts-playback.mjs"' \
  'createTtsRun({' \
  'warn: opts.warn' \
  'redact: redactSpokenText(text)' \
  'requestTtsPlayback({' \
  'tts.track(child);' \
  'tts.exited(code, signal);' \
  'tts.spawnFailed(e);' \
  'tts.timedOut();' \
  'tts.stopped();'; do
  grep -Fq "$needle" "$macTs" || {
    echo "ERROR: extensions/patches/picrophone/patch-tts.sh: the picrophone tts-diagnostics patch did not apply ('$needle' absent)." >&2
    echo "       The extension source changed (version bump?); re-verify the substituteInPlace needles against the new mac.ts." >&2
    exit 1
  }
done

grep -Fq 'warn?: (message: string) => void;' "$protocolTs" || {
  echo "ERROR: extensions/patches/picrophone/patch-tts.sh: SpeakOptions still has no warn sink." >&2
  exit 1
}
for provider in "$systemTs" "$qwenTs"; do
  grep -Fq 'warn: opts.warn' "$provider" || {
    echo "ERROR: extensions/patches/picrophone/patch-tts.sh: $provider does not pass the warn sink to speak()." >&2
    exit 1
  }
done
grep -Fq 'ctx.ui.notify("picrophone: " + message, "error")' "$indexTs" || {
  echo "ERROR: extensions/patches/picrophone/patch-tts.sh: index.ts does not route the tts warning to Pi's UI." >&2
  exit 1
}
[ "$(grep -Fc 'warn })' "$indexTs")" = 2 ] || {
  echo "ERROR: extensions/patches/picrophone/patch-tts.sh: not both speak() calls in index.ts carry the warn sink." >&2
  exit 1
}

# The synth never runs in the sandbox: speak() builds no command line.
! grep -Fq 'args.push("--voice", opts.voiceId);' "$macTs" || {
  echo "ERROR: extensions/patches/picrophone/patch-tts.sh: mac.ts still builds the tts command line inside the sandbox." >&2
  exit 1
}

# startStt() keeps its own `--engine` push: speak()'s command line is the only
# one this patch removes.
grep -Fq $'\t\tif (opts.engine) args.push("--engine", opts.engine);' "$macTs" || {
  echo "ERROR: extensions/patches/picrophone/patch-tts.sh: mac.ts lost startStt()'s --engine push (the tts patch over-matched)." >&2
  exit 1
}

# Spoken text stays out of the log file, and out of the modules' hands.
! grep -Eq 'log\([^)]*text' "$macTs" || {
  echo "ERROR: extensions/patches/picrophone/patch-tts.sh: mac.ts logs the spoken text." >&2
  exit 1
}
! grep -Eq 'log\([^)]*(text|spoken)' "$macDir/tts-playback.mjs" || {
  echo "ERROR: extensions/patches/picrophone/patch-tts.sh: tts-playback.mjs logs the spoken text." >&2
  exit 1
}
! grep -Fq 'appendFileSync' "$macDir/tts-diagnostics.mjs" || {
  echo "ERROR: extensions/patches/picrophone/patch-tts.sh: tts-diagnostics.mjs persists to disk." >&2
  exit 1
}
