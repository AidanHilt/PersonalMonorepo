{
  config,
  lib,
  pkgs,
  ...
}:
let
  role = "rclone";
  roleConfig = config.roles.rclone;
  inherit (roleConfig) identity;
  inherit (identity) username userBase;

  resolveDir = override: default: if override != null then override else default;

  wallpaperDir = resolveDir roleConfig.wallpaperDir "${userBase}/${username}/Wallpapers";
  keePassDir = resolveDir roleConfig.keePassDir "${userBase}/${username}/KeePass";
  atilsConfigDir = resolveDir roleConfig.atilsConfigDir "${userBase}/${username}/.atils";

  constants = import ../universal/_rclone-constants.nix {
    inherit
      pkgs
      wallpaperDir
      keePassDir
      atilsConfigDir
      ;
  };

  shared = import ../universal/_rclone.nix {
    inherit
      lib
      pkgs
      userBase
      username
      constants
      ;
  };

  syncService = drive: target: {
    environment = constants.environmentVariables;
    script = ''
      set -xe
      ${pkgs.rclone}/bin/rclone bisync ${drive} ${target} --drive-skip-gdocs --resilient --create-empty-src-dirs --fix-case --slow-hash-sync-only --resync --config ${userBase}/${username}/.config/rclone/rclone.conf
    '';

    serviceConfig = {
      Type = "oneshot";
      User = "root";
    };
  };
in
{
  imports = [
    (import ../../shared-groups/participant.nix {
      inherit role;
      groups = [ "identity" ];
    })

    ../universal/_rclone-options.nix
  ];

  config = lib.mkIf roleConfig.enable (
    lib.mkMerge [
      shared

      {
        systemd = {
          timers = lib.genAttrs [ "wallpaper-sync" "keepass-sync" "atils-sync" ] (name: {
            wantedBy = [ "timers.target" ];
            timerConfig = {
              OnBootSec = "5m";
              OnUnitActiveSec = "5m";
              Unit = "${name}.service";
            };
          });

          services = {
            wallpaper-sync = syncService "drive:Wallpapers" "$WALLPAPER_DIR";
            keepass-sync = syncService "drive:KeePass" "$KEEPASS_DIR";
            atils-sync = syncService "drive:ATILS" "$ATILS_CONFIG_DIRECTORY/contexts";
          };
        };
      }
    ]
  );
}
