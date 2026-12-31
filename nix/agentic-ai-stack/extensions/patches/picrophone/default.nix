# picrophone's build-time source patches.
#
# The eight .mjs files here are the modules the install fragments write beside
# mac.ts; they are also the text extra-extensions.nix exports for the flake
# checks to run under `node --test`. The fragments run in order, in one shell,
# from npmExtensions' installPhase, and share the $macDir/$macTs that
# patch-mac-open.sh defines.
{ lib }:
let
  # var: the shell variable a fragment copies the module from; export: the name
  # extra-extensions.nix re-exports for the flake checks.
  modules = [
    {
      var = "PICROPHONE_OPEN_DIAGNOSTICS";
      export = "picrophoneOpenDiagnostics";
      path = ./open-diagnostics.mjs;
    }
    {
      var = "PICROPHONE_VOICE_LAUNCH";
      export = "picrophoneVoiceLaunch";
      path = ./voice-launch.mjs;
    }
    {
      var = "PICROPHONE_TTS_DIAGNOSTICS";
      export = "picrophoneTtsDiagnostics";
      path = ./tts-diagnostics.mjs;
    }
    {
      var = "PICROPHONE_TTS_PLAYBACK";
      export = "picrophoneTtsPlayback";
      path = ./tts-playback.mjs;
    }
    {
      var = "PICROPHONE_WAKE_PHRASES";
      export = "picrophoneWakePhrases";
      path = ./wake-phrases.mjs;
    }
    {
      var = "PICROPHONE_VOICE_CONFIG";
      export = "picrophoneVoiceConfig";
      path = ./voice-config.mjs;
    }
    {
      var = "PICROPHONE_ACK_TIMER";
      export = "picrophoneAckTimer";
      path = ./ack-timer.mjs;
    }
    {
      var = "PICROPHONE_FOLLOW_UP_WINDOW";
      export = "picrophoneFollowUpWindow";
      path = ./follow-up-window.mjs;
    }
  ];

  # Shell assignments, not placeholders substituted into the fragments: a store
  # path interpolated here keeps its build-input context, which a text
  # substitution would drop.
  moduleVars = lib.concatMapStringsSep "\n" (m: "${m.var}=\"${m.path}\"") modules;
in
{
  install = [
    moduleVars
  ]
  ++ map builtins.readFile [
    ./patch-mac-open.sh
    ./patch-mac-launch.sh
    ./patch-tts.sh
    ./patch-index-voice.sh
    ./patch-index-follow-up.sh
  ];

  # The exact text each install fragment writes beside mac.ts.
  passthru = lib.listToAttrs (map (m: lib.nameValuePair m.export (builtins.readFile m.path)) modules);
}
