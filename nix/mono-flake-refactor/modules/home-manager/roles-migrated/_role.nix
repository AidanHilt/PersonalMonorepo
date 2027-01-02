{
  lib,
  config,
  role,
  groups ? [ ],
  defaultEnable ? false,
  settings,
}:
{
  imports = [
    (import ../../shared-groups/hm-participant.nix {
      inherit role groups defaultEnable;
    })
  ];

  config = lib.mkIf config.roles.${role}.enable settings;
}
