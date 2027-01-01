{
  config,
  lib,
  inputs,
  globals,
  pkgs,
  pkgs-unstable,
  monoLib,
  machineDir,
  machine-config,
  ...
}:
let
  role = "universalBase";
  roleConfig = config.roles.${role};
  inherit (roleConfig) identity;
  inherit (identity) username;

  update = import ./_update.nix { inherit pkgs; };

  piUser = import ./_pi-user.nix {
    inherit
      lib
      pkgs
      pkgs-unstable
      username
      ;
  };

  hostHomeManager = import ./_home-manager.nix {
    inherit
      inputs
      globals
      pkgs
      monoLib
      machine-config
      username
      ;
    inherit (config) machine;
    homeModule = import ../../../machines/${machineDir}/home.nix {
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
in
{
  imports = [
    (import ../../shared-groups/participant.nix {
      inherit role;
      groups = [ "identity" ];
      defaultEnable = true;
    })
  ];

  options.roles.universalBase.homeManager.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Whether the foundation wires Home Manager from the host's home.nix.";
  };

  config = lib.mkIf roleConfig.enable (
    lib.mkMerge [
      {
        nix = {
          registry.nixpkgs.flake = lib.mkIf (!pkgs.stdenv.hostPlatform.isDarwin) inputs.nixpkgs;
          channel.enable = false;
          nixPath = [ "nixpkgs=${inputs.nixpkgs}" ];
          settings = {
            experimental-features = [
              "nix-command"
              "flakes"
            ];
            substituters = [
              "https://nix-community.cachix.org"
              "https://cache.nixos.org/"
            ];
            trusted-public-keys = [
              "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
            ];
          };
        };

        networking.hostName = identity.hostname;

        environment.systemPackages = [
          pkgs.git
          pkgs.vim
          pkgs.eza
        ];

        users.users.${username} = {
          home = "${identity.userBase}/${username}";
          openssh.authorizedKeys.keys = [
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIImw5CsGmsR1WTunv5bvNcozmoUSgJf76RMvy6SZtA2R aidan@hyperion"
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEEAi2UjaWUsDVY6wUMMcIjDXzyizhax86Z0J2I6fYM0 nixos@nixos"
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICWRZws+JjItD7G/MgDqvcj6OCLzizV87AcYJvxEHXys aidan@big-boi-desktop"
          ];
        };
      }

      update
      piUser

      (lib.mkIf roleConfig.homeManager.enable hostHomeManager)
    ]
  );
}
