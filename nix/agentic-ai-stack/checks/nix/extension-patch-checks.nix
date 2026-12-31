# Discovery over extensions/patches: the directory and fragment conventions, the
# execution order they imply, the two mistakes that must be fatal, and the
# exports the flake's checks consume.
#
# Everything here is asserted at EVAL time against fixture trees under
# checks/fixtures/ (a patch tree is a directory of directories, so it cannot be
# built by a derivation) except the last check, which pins the real tree.

{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

let
  lib = pkgs.lib;

  # A patch directory's discovery is fatal on a malformed tree, so "rejected"
  # means the evaluation of the discovered phase threw.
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
  # A patched extension is a directory with fragments, and a fragment is a file:
  # both levels are discovered, so an extension or a fragment added to the tree
  # needs no central list edited. Also pins the ordering rule (directories by
  # name, then fragments by their NN- prefix, then the module's own lines) and
  # the two names a module file's name derives.
  extension-patch-discovery =
    let
      fixture = import ../../extensions/patches {
        inherit lib;
        dir = ../../checks/fixtures/patches-discovery;
      };
      assignment = builtins.head fixture.install;
      # A fragment is a file (so it ends in a newline); a module's own install
      # line is a Nix string (so it need not).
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
    pkgs.runCommand "extension-patch-discovery-check" { } ''
      touch $out
    '';

  # The three malformed trees. Each has to fail evaluation loudly rather than
  # patch nothing, apply a fragment at an arbitrary position, or let one export
  # silently replace another.
  extension-patch-validation =
    assert lib.assertMsg (rejects ../../checks/fixtures/patches-duplicate-passthru)
      "extensions/patches: a module re-declaring a passthru export its own module file derives must be an evaluation error, not a silent override";
    assert lib.assertMsg (rejects ../../checks/fixtures/patches-malformed-module)
      "extensions/patches: a default.nix that is not a ({ lib }: { install ? [ ]; passthru ? { }; }) function must be an evaluation error";
    assert lib.assertMsg (rejects ../../checks/fixtures/patches-malformed-fragment)
      "extensions/patches: a fragment without the NN-<words>.sh shape must be an evaluation error, not an arbitrary position in the phase";
    pkgs.runCommand "extension-patch-validation-check" { } ''
      touch $out
    '';

  # The real tree, as the bundle consumes it: the same two directories and the
  # same 13 picrophone phase lines in the same order as before discovery
  # (assignments, then the five fragments), and the complete set of module
  # exports, as the aggregator derives them and as the built bundle carries
  # them. The build half of the contract is the aggregate building
  # pi-extra-extensions itself, which runs the phase.
  extension-patch-exports =
    let
      discovered = import ../../extensions/patches { inherit lib; };

      # The derivation carries stdenv's own attributes too, so the bundle's
      # patch exports are checked by name rather than by enumerating it.
      bundle = self.packages.${system}.pi-extra-extensions;
      missingExports = builtins.filter (
        name: !(bundle ? ${name}) || !(builtins.isString bundle.${name})
      ) expectedExports;
      expectedExports = [
        "picrophoneAckTimer"
        "picrophoneFollowUpWindow"
        "picrophoneOpenDiagnostics"
        "picrophoneTtsDiagnostics"
        "picrophoneTtsPlayback"
        "picrophoneVoiceConfig"
        "picrophoneVoiceLaunch"
        "picrophoneWakePhrases"
      ];

      # One distinctive marker per phase line, in the order the phase must run.
      markers = [
        ".agent/validated.json"
        "PICROPHONE_ACK_TIMER=\""
        "PICROPHONE_FOLLOW_UP_WINDOW=\""
        "PICROPHONE_OPEN_DIAGNOSTICS=\""
        "PICROPHONE_TTS_DIAGNOSTICS=\""
        "PICROPHONE_TTS_PLAYBACK=\""
        "PICROPHONE_VOICE_CONFIG=\""
        "PICROPHONE_VOICE_LAUNCH=\""
        "PICROPHONE_WAKE_PHRASES=\""
        "macDir=\"$out/node_modules/picrophone/extension/voice/native\""
        "requestVoiceLaunch"
        "createTtsRun"
        "startAcknowledgment"
        "createFollowUpWindow"
      ];
      mismatched = lib.findFirst (
        n: !(lib.hasInfix (builtins.elemAt markers n) (builtins.elemAt discovered.install n))
      ) null (lib.range 0 (lib.length markers - 1));
    in
    assert lib.assertMsg
      (
        discovered.extensions == [
          "pi-subagents-worktrees"
          "picrophone"
        ]
      )
      "extensions/patches: the real tree's patch directories must stay pi-subagents-worktrees then picrophone (got ${builtins.toJSON discovered.extensions})";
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
