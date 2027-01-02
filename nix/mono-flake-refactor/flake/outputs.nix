{
  root,
  inputs,
  self,
  nixpkgs,
  darwin,
}:
let
  inherit (nixpkgs) lib;

  monoLib = import (root + "/internal-lib/default.nix") {
    inherit
      nixpkgs
      darwin
      inputs
      ;
  };

  globals = {
    personalMonorepoBranch = "project-rockhard/backup-audit";
    personalMonorepoURL = "https://github.com/AidanHilt/PersonalMonorepo";
  };

  allSystems = import inputs.systems;
  systems = lib.filter (sys: builtins.pathExists (root + "/machines/${sys}")) allSystems;

  # Lets us build extra pkg objects from inputs, to easily manage multiple pins
  extraPkgsInputs = {
    unstable = inputs.nixpkgs-unstable;
  };

  localPackageFiles = lib.filterAttrs (name: type: type == "regular" && lib.hasSuffix ".nix" name) (
    builtins.readDir (root + "/modules/packages")
  );

  localOverlay = final: _super: {
    local = lib.mapAttrs' (
      name: _:
      lib.nameValuePair (lib.removeSuffix ".nix" name) (
        final.callPackage (root + "/modules/packages/${name}") { }
      )
    ) localPackageFiles;
  };

  baseOverlays = [
    inputs.nur.overlays.default
    inputs.agenix.overlays.default
    inputs.nix-vscode-extensions.overlays.default
    inputs.nix-cachyos-kernel.overlays.default
    inputs.pf2tools-nix.overlays.default
    localOverlay
  ];

  platformOverlays = {
    "aarch64-darwin" = [
      (self: super: { nodejs = super.nodejs_22; })
    ];
  };

  pkgsFor = monoLib.packages.genPkgsFor inputs.systems baseOverlays platformOverlays;
  extraPkgsFor = monoLib.packages.genExtraPkgsFor inputs.systems extraPkgsInputs;

  allConfigs = monoLib.configs.buildAllConfigs {
    inherit
      systems
      pkgsFor
      extraPkgsFor
      inputs
      globals
      ;
    machinesDir = root + "/machines";
    overlays = baseOverlays;
    inherit platformOverlays;
  };

  hostReport = builtins.toJSON (
    lib.mapAttrs (_hostname: hostConfig: hostConfig.config.system.build.toplevel.name) (
      allConfigs.nixosConfigurations // allConfigs.darwinConfigurations
    )
  );
in
{
  inherit (allConfigs) darwinConfigurations nixosConfigurations;

  checks = import ../checks {
    inherit
      root
      lib
      inputs
      darwin
      pkgsFor
      systems
      monoLib
      allConfigs
      hostReport
      ;
  };
}
