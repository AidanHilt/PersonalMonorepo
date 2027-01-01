{
  lib,
  inputs,
  monoLib,
  root,
  fixtures,
}:
let
  inherit (fixtures)
    check
    case
    throws
    universal
    nixosSharedRoles
    mkNixos
    ;

  bootstrapIso = mkNixos {
    machineDir = "x86_64-linux/iso-image-x86_64";
    modules = nixosSharedRoles ++ [
      (root + "/modules/shared-machine-configs/bootstrap-image.nix")
      {
        roles = {
          universalBase.enable = false;
          linuxUniversal.enable = false;
        };
      }
      (
        { config, pkgs, ... }:
        import (universal "_home-manager") {
          inherit
            inputs
            monoLib
            pkgs
            ;
          globals = { };
          machine-config = { };
          username = "root";
          homeModule = import (root + "/machines/x86_64-linux/iso-image-x86_64/home.nix") {
            inherit
              inputs
              monoLib
              pkgs
              ;
            globals = { };
            machine-config = { };
            inherit (pkgs) system;
            lib = inputs.home-manager.lib;
          };
          inherit (config) machine;
        }
      )
    ];
  };
in
{
  problems = case "bootstrap-image" [
    (check "the foundation roles stay explicitly disabled"
      [
        false
        false
      ]
      [
        bootstrapIso.config.roles.universalBase.enable
        bootstrapIso.config.roles.linuxUniversal.enable
      ]
    )
    (check "the bootstrap image keeps its own hostname" "nixos-bootstrap"
      bootstrapIso.config.networking.hostName
    )
    (check "the bootstrap image keeps root login" "yes"
      bootstrapIso.config.services.openssh.settings.PermitRootLogin
    )
    (check "the bootstrap image keeps its own root keys" 3 (
      builtins.length bootstrapIso.config.users.users.root.openssh.authorizedKeys.keys
    ))
    (check "the bootstrap image keeps its console autologin" "root"
      bootstrapIso.config.services.getty.autologinUser
    )
    (check "the bootstrap image keeps passwordless wheel" false
      bootstrapIso.config.security.sudo.wheelNeedsPassword
    )
    (check "no primary user is created" false (bootstrapIso.config.users.users ? fixture-user))
    (check "no primary user group is created" false (bootstrapIso.config.users.groups ? fixture-user))
    (throws "no primary user name is required" bootstrapIso.config.machine.identity.username)
    (check "Home Manager is wired for root" "root"
      bootstrapIso.config.home-manager.users.root.home.username
    )
    (check "Home Manager declares no primary user" false (
      bootstrapIso.config.home-manager.users ? fixture-user
    ))
  ];
}
