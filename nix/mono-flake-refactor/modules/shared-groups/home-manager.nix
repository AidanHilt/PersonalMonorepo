{ lib, ... }:
let
  util = import ./util.nix { inherit lib; };
  groups = builtins.attrNames (import ./registry.nix);
in
{
  options._sharedGroups = {
    contributions = lib.genAttrs groups (
      _:
      lib.mkOption {
        type = lib.types.listOf lib.types.unspecified;
        default = [ ];
        description = "Definitions this Home Manager user contributes to the group, forwarded to the system side.";
      }
    );

    participants = lib.genAttrs groups (
      _:
      lib.mkOption {
        type = lib.types.listOf util.participantType;
        default = [ ];
        description = "Home Manager roles declaring participation in the group.";
      }
    );
  };
}
