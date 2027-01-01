{
  config,
  lib,
  ...
}:
let
  role = "vscodeServer";
in
{
  imports = [
    (import ../../shared-groups/participant.nix {
      inherit role;
      groups = [ ];
    })
  ];

  # The SSH remote extension's server expects a dynamic loader.
  config = lib.mkIf config.roles.${role}.enable {
    programs.nix-ld.enable = true;
  };
}
