{
  inputs,
  globals,
  pkgs,
  monoLib,
  machine-config,
  machineDir,
  ...
}:

{
  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    backupFileExtension = "bak";
    extraSpecialArgs = {
      inherit
        inputs
        globals
        pkgs
        monoLib
        machine-config
        ;
    };
    users.${machine-config.username} = import ../../../machines/${machineDir}/home.nix {
      inherit
        inputs
        globals
        pkgs
        monoLib
        machine-config
        ;
      inherit (pkgs) system;
      lib = inputs.home-manager.lib;
    };
  };
}
