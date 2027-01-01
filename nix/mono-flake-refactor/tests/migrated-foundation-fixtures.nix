{
  lib,
  inputs,
  homeManager,
  sharedGroups,
  root,
  monoLib,
  darwin,
}:
let
  check =
    name: expected: actual:
    lib.optional (
      expected != actual
    ) "${name}: want ${builtins.toJSON expected}, got ${builtins.toJSON actual}";

  throws =
    name: value:
    lib.optional (builtins.tryEval (builtins.deepSeq value true)).success "${name}: want an evaluation failure, got a value";

  case =
    name: checks:
    let
      flat = lib.concatLists checks;
    in
    if (builtins.tryEval (builtins.deepSeq flat true)).success then
      flat
    else
      [ "${name}: evaluation failed" ];

  universal = name: root + "/modules/roles-migrated/universal/${name}.nix";
  nixosRole = name: root + "/modules/roles-migrated/nixos/${name}.nix";
  darwinRole = name: root + "/modules/roles-migrated/darwin/${name}.nix";

  nixosSharedRoles = [
    (universal "universal-base")
    (universal "development-machine")
    (universal "kubernetes-admin")
    (universal "personal-development")
    (universal "ttrpgs")
    (nixosRole "linux-universal")
    (nixosRole "hosts")
    (nixosRole "locale-and-time")
    (nixosRole "vscode-server")
    (nixosRole "rclone")
  ];

  mkNixos =
    {
      machineDir ? "x86_64-linux/fixture-host",
      modules ? [ ],
    }:
    lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        homeManager.nixosModules.home-manager
        inputs.agenix.nixosModules.default
        sharedGroups.system
        {
          _module.args = {
            inherit
              machineDir
              inputs
              monoLib
              ;
            globals = { };
            machine-config = { };
            pkgs-unstable = inputs.nixpkgs-unstable.legacyPackages.x86_64-linux;
          };
        }
      ]
      ++ modules;
    };

  mkDarwin =
    {
      machineDir ? "aarch64-darwin/fixture-mac",
      modules ? [ ],
    }:
    darwin.lib.darwinSystem {
      system = "aarch64-darwin";
      modules = [
        homeManager.darwinModules.home-manager
        inputs.agenix.darwinModules.default
        sharedGroups.system
        {
          _module.args = {
            inherit
              machineDir
              inputs
              monoLib
              ;
            globals = { };
            machine-config = { };
            pkgs-unstable = inputs.nixpkgs-unstable.legacyPackages.aarch64-darwin;
          };
        }
      ]
      ++ modules;
    };

  homeModuleProbe =
    { sharedGroups, ... }:
    {
      home = {
        username = "fixture-user";
        homeDirectory = "/home/fixture-user";
        stateVersion = "26.05";
        sessionVariables.probe-hostname = sharedGroups.values.identity.hostname;
      };
    };
in
{
  inherit
    check
    throws
    case
    universal
    nixosRole
    darwinRole
    nixosSharedRoles
    mkNixos
    mkDarwin
    homeModuleProbe
    ;
}
