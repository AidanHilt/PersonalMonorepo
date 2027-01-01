{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

let
  lib = pkgs.lib;

  rejects =
    dir:
    let
      discovered = import ../../extensions/patches {
        inherit lib dir;
      };
    in
    !(builtins.tryEval (builtins.deepSeq discovered discovered)).success;
in
{
  extension-patch-discovery =
    let
      fixture = import ../../extensions/patches {
        inherit lib;
        dir = ../../checks/fixtures/patches-discovery;
      };
      assignment = builtins.head fixture.install;
      fragments = map (text: lib.removeSuffix "\n" text) (lib.drop 1 fixture.install);
      expectedFragments = [
        "echo alpha-10-first"
        "echo alpha-20-second"
        "echo alpha-extra"
        "echo beta-30-third"
      ];
    in
    assert lib.assertMsg
      (
        fixture.extensions == [
          "alpha-extension"
          "beta"
        ]
      )
      "extensions/patches: patch directories must be discovered from the filesystem in name order (got ${builtins.toJSON fixture.extensions})";
    assert lib.assertMsg (lib.hasPrefix "ALPHA_EXTENSION_TWO_WORDS=\"" assignment)
      "extensions/patches: two-words.mjs in alpha-extension/ must be assigned to $ALPHA_EXTENSION_TWO_WORDS before any fragment runs (got ${assignment})";
    assert lib.assertMsg (lib.hasSuffix "-two-words.mjs\"" assignment)
      "extensions/patches: a module variable must carry the module's own store path (got ${assignment})";
    assert lib.assertMsg (fragments == expectedFragments)
      "extensions/patches: a directory's fragments must run in name order, then the module's own install lines (got ${builtins.toJSON fragments})";
    assert lib.assertMsg
      (
        builtins.attrNames fixture.passthru == [
          "alphaExtensionTwoWords"
          "betaDeclared"
        ]
      )
      "extensions/patches: a module file must be exported as <extension><Words>, beside any export the module declares (got ${builtins.toJSON (builtins.attrNames fixture.passthru)})";
    assert lib.assertMsg
      (lib.all (
        line:
        !(lib.hasInfix "NOTES" line)
        && !(lib.hasInfix "notes.yml" line)
        && !(lib.hasInfix "notes.yaml" line)
      ) fixture.install)
      "extensions/patches: a *.yaml/*.yml data file must be accepted and ignored -- no shell variable, no phase line, no passthru export (got ${builtins.toJSON fixture.install})";
    pkgs.runCommand "extension-patch-discovery-check" { } ''
      touch $out
    '';

  extension-patch-validation =
    assert lib.assertMsg (rejects ../../checks/fixtures/patches-duplicate-passthru)
      "extensions/patches: a module re-declaring a passthru export its own module file derives must be an evaluation error, not a silent override";
    assert lib.assertMsg (rejects ../../checks/fixtures/patches-malformed-module)
      "extensions/patches: a default.nix that is not a ({ lib }: { install ? [ ]; passthru ? { }; }) function must be an evaluation error";
    assert lib.assertMsg (rejects ../../checks/fixtures/patches-malformed-fragment)
      "extensions/patches: a fragment without the NN-<words>.sh shape must be an evaluation error, not an arbitrary position in the phase";
    assert lib.assertMsg (rejects ../../checks/fixtures/patches-unexpected-file)
      "extensions/patches: a regular file that is not default.nix, a *.sh fragment, a *.mjs module or a *.yaml/*.yml data file must be an evaluation error";
    pkgs.runCommand "extension-patch-validation-check" { } ''
      touch $out
    '';

  extension-patch-exports =
    let
      discovered = import ../../extensions/patches { inherit lib; };

      bundle = self.packages.${system}.pi-extra-extensions;
      missingExports = builtins.filter (
        name: !(bundle ? ${name}) || !(builtins.isString bundle.${name})
      ) expectedExports;
      expectedExports = [
        "piSoundNotifyCustomSystemAlert"
        "picrophoneAckTimer"
        "picrophoneAcknowledgments"
        "picrophoneFollowUpWindow"
        "picrophoneOpenDiagnostics"
        "picrophoneTtsDiagnostics"
        "picrophoneTtsPlayback"
        "picrophoneVoiceConfig"
        "picrophoneVoiceLaunch"
        "picrophoneWakeBargeIn"
        "picrophoneWakePhrases"
      ];

      markers = [
        "PI_SOUND_NOTIFY_CUSTOM_SYSTEM_ALERT=\""
        "soundDir=\"$out/node_modules/@john95ac/pi-sound-notify-custom\""
        ".agent/validated.json"
        "PICROPHONE_ACK_TIMER=\""
        "PICROPHONE_ACKNOWLEDGMENTS=\""
        "PICROPHONE_FOLLOW_UP_WINDOW=\""
        "PICROPHONE_OPEN_DIAGNOSTICS=\""
        "PICROPHONE_TTS_DIAGNOSTICS=\""
        "PICROPHONE_TTS_PLAYBACK=\""
        "PICROPHONE_VOICE_CONFIG=\""
        "PICROPHONE_VOICE_LAUNCH=\""
        "PICROPHONE_WAKE_BARGE_IN=\""
        "PICROPHONE_WAKE_PHRASES=\""
        "macDir=\"$out/node_modules/picrophone/extension/voice/native\""
        "requestVoiceLaunch"
        "createTtsRun"
        "startAcknowledgment"
        "createFollowUpWindow"
        "cp \"$PICROPHONE_ACKNOWLEDGMENTS\""
        "acknowledgments.yaml"
      ];
      mismatched = lib.findFirst (
        n: !(lib.hasInfix (builtins.elemAt markers n) (builtins.elemAt discovered.install n))
      ) null (lib.range 0 (lib.length markers - 1));
    in
    assert lib.assertMsg
      (
        discovered.extensions == [
          "pi-sound-notify-custom"
          "pi-subagents-worktrees"
          "picrophone"
        ]
      )
      "extensions/patches: the real tree's patch directories must stay pi-sound-notify-custom then pi-subagents-worktrees then picrophone (got ${builtins.toJSON discovered.extensions})";
    assert lib.assertMsg (lib.length discovered.install == lib.length markers)
      "extensions/patches: the phase must hold exactly ${toString (lib.length markers)} lines (got ${toString (lib.length discovered.install)}): ${builtins.toJSON discovered.install}";
    assert lib.assertMsg (mismatched == null)
      "extensions/patches: phase line ${toString mismatched} must hold ${builtins.toJSON (builtins.elemAt markers mismatched)} (got ${builtins.toJSON (builtins.elemAt discovered.install mismatched)})";
    assert lib.assertMsg (builtins.attrNames discovered.passthru == expectedExports)
      "extensions/patches: the discovered tree must export exactly the picrophone module texts (got ${builtins.toJSON (builtins.attrNames discovered.passthru)})";
    assert lib.assertMsg (missingExports == [ ])
      "extensions/patches: the built bundle must carry every module export as a string (missing or non-string: ${builtins.toJSON missingExports})";
    pkgs.runCommand "extension-patch-exports-check" { } ''
      touch $out
    '';
}
