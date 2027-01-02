{
  inputs,
  globals,
  pkgs,
  machine-config,
  lib,
  ...
}:

let
  constants = import ../universal/_rclone-constants.nix { inherit pkgs machine-config lib; };
in

{
  imports = [
    ../universal/_rclone.nix
  ];

  systemd = {
    timers = {
      wallpaper-sync = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "5m";
          OnUnitActiveSec = "5m";
          Unit = "wallpaper-sync.service";
        };
      };

      keepass-sync = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "5m";
          OnUnitActiveSec = "5m";
          Unit = "keepass-sync.service";
        };
      };

      atils-sync = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "5m";
          OnUnitActiveSec = "5m";
          Unit = "atils-sync.service";
        };
      };
    };

    services = {
      wallpaper-sync = {
        environment = constants.environmentVariables;
        script = ''
          set -xe
          ${pkgs.rclone}/bin/rclone bisync drive:Wallpapers $WALLPAPER_DIR --drive-skip-gdocs --resilient --create-empty-src-dirs --fix-case --slow-hash-sync-only --resync --config /home/${machine-config.username}/.config/rclone/rclone.conf
        '';

        serviceConfig = {
          Type = "oneshot";
          User = "root";
        };
      };

      keepass-sync = {
        environment = constants.environmentVariables;
        script = ''
          set -xe
          ${pkgs.rclone}/bin/rclone bisync drive:KeePass $KEEPASS_DIR --drive-skip-gdocs --resilient --create-empty-src-dirs --fix-case --slow-hash-sync-only --resync --config /home/${machine-config.username}/.config/rclone/rclone.conf
        '';

        serviceConfig = {
          Type = "oneshot";
          User = "root";
        };
      };

      atils-sync = {
        environment = constants.environmentVariables;
        script = ''
          set -xe
          ${pkgs.rclone}/bin/rclone bisync drive:ATILS $ATILS_CONFIG_DIRECTORY/contexts --exclude= --drive-skip-gdocs --resilient --create-empty-src-dirs --fix-case --slow-hash-sync-only --resync --config /home/${machine-config.username}/.config/rclone/rclone.conf
        '';

        serviceConfig = {
          Type = "oneshot";
          User = "root";
        };
      };
    };
  };
}
