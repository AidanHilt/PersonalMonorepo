{ lib }:
let
  inherit (lib)
    defaultOverridePriority
    mkIf
    mkMerge
    mkOverride
    types
    ;
in
{
  groupType = build: context: types.submodule (build context);

  participantType = types.submodule {
    options = {
      name = lib.mkOption { type = types.str; };
      enabled = lib.mkOption { type = types.bool; };
    };
  };

  # Group defaults come from `machineDir` (the flake's `<system>/<name>`
  # specialArg), never from config: a type is forced before config exists.
  contextDefaults =
    machineDir:
    let
      parts = if machineDir == null then [ ] else lib.splitString "/" machineDir;
    in
    {
      hostname = if parts == [ ] then "localhost" else lib.last parts;
      userBase = if parts != [ ] && lib.hasSuffix "darwin" (lib.head parts) then "/Users" else "/home";
    };

  forward =
    option:
    mkIf (option.isDefined or false) (
      mkMerge (
        map (mkOverride (option.highestPrio or defaultOverridePriority)) (option.definitions or [ ])
      )
    );
}
