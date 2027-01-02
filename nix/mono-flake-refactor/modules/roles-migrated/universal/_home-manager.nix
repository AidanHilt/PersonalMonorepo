{
  inputs,
  globals,
  pkgs,
  monoLib,
  machine-config,
  username,
  machine,
  homeModule,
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
      sharedGroups = {
        values = machine;
      };
    };
    sharedModules = [ (import ../../shared-groups).homeManager ];
    users.${username} = homeModule;
  };
}
