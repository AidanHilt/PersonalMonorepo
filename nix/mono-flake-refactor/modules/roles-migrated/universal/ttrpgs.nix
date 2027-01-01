{
  config,
  lib,
  pkgs,
  ...
}:
let
  role = "ttrpgs";
in
{
  imports = [
    (import ../../shared-groups/participant.nix {
      inherit role;
      groups = [ ];
    })
  ];

  config = lib.mkIf config.roles.${role}.enable {
    environment.systemPackages = [
      pkgs.pf2monster
      pkgs.pf2scribe
    ];
  };
}
