#!/usr/bin/env bash
soundDir="$out/node_modules/@john95ac/pi-sound-notify-custom"
indexTs="$soundDir/index.ts"
cp "$PI_SOUND_NOTIFY_CUSTOM_SYSTEM_ALERT" "$soundDir/system-alert.mjs"

substituteInPlace "$indexTs" \
  --replace $'import { spawn } from "node:child_process";' \
  $'import { spawn } from "node:child_process";\nimport { SYSTEM_ALERT_FILE, playSystemAlert, systemAlertToolResult } from "./system-alert.mjs";'

substituteInPlace "$indexTs" \
  --replace $'\t\tasync execute(_toolCallId, params: { file: string }, _signal, _onUpdate) {\n\t\t\tconst soundPath = path.join(getSoundDir(), params.file);' \
  $'\t\tasync execute(_toolCallId, params: { file: string }, _signal, _onUpdate) {\n\t\t\tif (params.file === SYSTEM_ALERT_FILE) {\n\t\t\t\treturn systemAlertToolResult(await playSystemAlert({ env: process.env }));\n\t\t\t}\n\t\t\tconst soundPath = path.join(getSoundDir(), params.file);'

for needle in \
  'import { SYSTEM_ALERT_FILE, playSystemAlert, systemAlertToolResult } from "./system-alert.mjs";' \
  'if (params.file === SYSTEM_ALERT_FILE) {' \
  'return systemAlertToolResult(await playSystemAlert({ env: process.env }));' \
  'const soundPath = path.join(getSoundDir(), params.file);'; do
  grep -Fq "$needle" "$indexTs" || {
    echo "ERROR: extensions/patches/pi-sound-notify-custom/10-system-alert.sh: the system-ping patch did not apply ('$needle' absent)." >&2
    echo "       The extension source changed (version bump?); re-verify the substituteInPlace needles against the new index.ts." >&2
    exit 1
  }
done

[ -f "$soundDir/system-alert.mjs" ] || {
  echo "ERROR: extensions/patches/pi-sound-notify-custom/10-system-alert.sh: system-alert.mjs was not written beside index.ts." >&2
  exit 1
}

[ "$(grep -Fc 'playSystemAlert(' "$indexTs")" = 1 ] || {
  echo "ERROR: extensions/patches/pi-sound-notify-custom/10-system-alert.sh: the fixed-alert branch is not the only place index.ts leaves the upstream playback flow." >&2
  exit 1
}
