#!/usr/bin/env bash
macDir="$out/node_modules/picrophone/extension/voice/native"
macTs="$macDir/mac.ts"
cp "$PICROPHONE_OPEN_DIAGNOSTICS" "$macDir/open-diagnostics.mjs"

substituteInPlace "$macTs" \
  --replace $'from "../protocol";' \
  $'from "../protocol";\nimport { createOpenLaunch, messageTypeName, OPEN_CONNECT_TIMEOUT_MS } from "./open-diagnostics.mjs";'

substituteInPlace "$macTs" \
  --replace $'\t\tconn = socket;' \
  $'\t\tconn = socket;\n\t\tlaunch.connected();'

substituteInPlace "$macTs" \
  --replace $'\t\t\t\tlog(`recv: ${JSON.stringify(obj)}`);' \
  $'\t\t\t\tlog(`recv type=${messageTypeName(obj)}`);'

substituteInPlace "$macTs" \
  --replace $'\t\t\t\tif (raw.length && raw[0] !== "{") log(`recv (unparsed): ${raw}`);' \
  $'\t\t\t\tif (raw.length && raw[0] !== "{") log(`recv (unparsed) ${raw.length} bytes`);'

substituteInPlace "$macTs" \
  --replace $'\tserver.on("error", (e) => log(`socket server error: ${String(e)}`));' \
  $'\tconst launch = createOpenLaunch({ timeoutMs: OPEN_CONNECT_TIMEOUT_MS, log, onMessage, cleanup });\n\n\tserver.on("error", (e) => launch.listenFailed(`socket server error: ${String(e)}`));'

substituteInPlace "$macTs" \
  --replace $'\t\tconst child: ChildProcess = spawn("open", args, { stdio: "ignore" });' \
  $'\t\tconst child: ChildProcess = spawn("open", args, { stdio: ["ignore", "ignore", "pipe"] });\n\t\tlaunch.track(child);'
substituteInPlace "$macTs" \
  --replace $'\t\t\tonMessage({ type: "warn", message: "failed to launch Picrophone.app" });' \
  $'\t\t\tlaunch.spawnFailed(e);'

substituteInPlace "$macTs" \
  --replace $'\t\tchild.on("exit", (code) => log(`open exited code=${code}`));' \
  $'\t\tchild.on("close", (code, signal) => launch.exited(code, signal));'

substituteInPlace "$macTs" \
  --replace $'\t\t\tstopped = true;' \
  $'\t\t\tstopped = true;\n\t\t\tlaunch.stopped();'

for needle in \
  'from "./open-diagnostics.mjs"' \
  'launch.track(child);' \
  'launch.connected();' \
  'launch.stopped();' \
  'launch.spawnFailed(e);' \
  'launch.listenFailed(' \
  'launch.exited(code, signal)' \
  'messageTypeName(obj)' \
  'OPEN_CONNECT_TIMEOUT_MS, log, onMessage, cleanup'; do
  grep -Fq "$needle" "$macTs" || {
    echo "ERROR: extensions/patches/picrophone/10-mac-open.sh: the picrophone open-diagnostics patch did not apply ('$needle' absent)." >&2
    echo "       The extension source changed (version bump?); re-verify the substituteInPlace needles against the new mac.ts." >&2
    exit 1
  }
done

! grep -Fq 'JSON.stringify(obj)' "$macTs" || {
  echo "ERROR: extensions/patches/picrophone/10-mac-open.sh: mac.ts still logs whole STT messages (transcripts)." >&2
  exit 1
}
