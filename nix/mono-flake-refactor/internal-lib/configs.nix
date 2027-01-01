{
  nixpkgs,
  darwin,
  inputs,
  monoLib,
}:

let
  inherit (nixpkgs) lib;
in

{
  # Build all configurations for the flake
  buildAllConfigs =
    {
      systems,
      machinesDir,
      pkgsFor,
      extraPkgsFor ? { },
      inputs,
      globals ? { },
      overlays ? [ ],
      platformOverlays ? { },
    }:
    let
      # Get all hosts by system
      hostsBySystem = lib.genAttrs systems (
        system:
        if builtins.pathExists (machinesDir + "/${system}") then
          monoLib.discovery.getConfigsForSystem system machinesDir
        else
          { }
      );

      # Build configurations for each system
      configsBySystem = lib.mapAttrs (
        system: hosts:
        monoLib.builders.mkSystemsForArch {
          inherit
            system
            hosts
            pkgsFor
            extraPkgsFor
            machinesDir
            inputs
            globals
            ;
        }
      ) hostsBySystem;

      # Separate Darwin and NixOS configs
      darwinSystems = lib.filter (s: lib.hasSuffix "darwin" s) systems;
      nixosSystems = lib.filter (s: !lib.hasSuffix "darwin" s) systems;

      darwinConfigs = lib.foldl' (
        acc: system: acc // (configsBySystem.${system} or { })
      ) { } darwinSystems;
      nixosConfigs = lib.foldl' (acc: system: acc // (configsBySystem.${system} or { })) { } nixosSystems;
    in
    {
      nixosConfigurations = nixosConfigs;
      darwinConfigurations = darwinConfigs;
    };
}
