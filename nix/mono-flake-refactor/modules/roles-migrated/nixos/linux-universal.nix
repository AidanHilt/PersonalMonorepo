{
  config,
  lib,
  pkgs,
  ...
}:
let
  role = "linuxUniversal";
  roleConfig = config.roles.${role};
  inherit (roleConfig) identity;
  inherit (identity) username;

  piUserLinux = import ./_pi-user-linux.nix { inherit username; };
in
{
  imports = [
    (import ../../shared-groups/participant.nix {
      inherit role;
      groups = [ "identity" ];
      defaultEnable = true;
    })
  ];

  config = lib.mkIf roleConfig.enable (
    lib.mkMerge [
      {
        users = {
          groups.${username} = { };

          users.${username} = {
            group = username;
            extraGroups = [
              "networkmanager"
              "wheel"
              "docker"
            ];
            isNormalUser = true;
            inherit (identity) hashedPassword;
          };

          defaultUserShell = pkgs.zsh;
        };

        system.stateVersion = "25.05";

        programs.zsh.enable = true;

        services.openssh.enable = true;
      }

      piUserLinux
    ]
  );
}
