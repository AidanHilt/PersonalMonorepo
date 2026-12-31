#!/usr/bin/env bash
# picrophone: launch Picrophone.app through the host helper.
#
# The sandbox may not reach LaunchServices at all, so the `open` child is
# replaced by one token-authenticated request to the voice launch helper the
# launcher started (see voice-launch.mjs beside this fragment, and the
# `picrophone-voice-launch` check). There is no direct-open fallback.
cp "$PICROPHONE_VOICE_LAUNCH" "$macDir/voice-launch.mjs"

substituteInPlace "$macTs" \
  --replace $'import { createOpenLaunch, messageTypeName, OPEN_CONNECT_TIMEOUT_MS } from "./open-diagnostics.mjs";' \
  $'import { createOpenLaunch, messageTypeName, OPEN_CONNECT_TIMEOUT_MS } from "./open-diagnostics.mjs";\nimport { requestVoiceLaunch } from "./voice-launch.mjs";'

substituteInPlace "$macTs" \
  --replace $'\t\tlog(`listening on ${sockPath}; launching: open ${args.join(" ")}`);' \
  $'\t\tlog(`listening on ${sockPath}; requesting a launch through the voice helper`);'

# args[0..2] are `-n <app> --args`: the executable and the app bundle are the
# helper's to choose, so only picrophone's own stt arguments travel.
substituteInPlace "$macTs" \
  --replace $'\t\tconst child: ChildProcess = spawn("open", args, { stdio: ["ignore", "ignore", "pipe"] });' \
  $'\t\tconst child: ChildProcess = requestVoiceLaunch({ argv: args.slice(3), log });'

for needle in \
  'from "./voice-launch.mjs"' \
  'requestVoiceLaunch({ argv: args.slice(3), log })' \
  'requesting a launch through the voice helper'; do
  grep -Fq "$needle" "$macTs" || {
    echo "ERROR: extensions/patches/picrophone/patch-mac-launch.sh: the picrophone voice-launch patch did not apply ('$needle' absent)." >&2
    echo "       The extension source changed (version bump?); re-verify the substituteInPlace needles against the new mac.ts." >&2
    exit 1
  }
done

# The sandbox must never hand an app to LaunchServices itself.
! grep -Fq 'spawn("open"' "$macTs" || {
  echo 'ERROR: extensions/patches/picrophone/patch-mac-launch.sh: mac.ts still spawns open directly (the launch belongs to the host helper).' >&2
  exit 1
}
