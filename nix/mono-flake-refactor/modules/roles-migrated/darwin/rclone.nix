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

  rcloneBin = "/run/current-system/sw/bin/rclone";

  bisyncAgent =
    {
      drive,
      target,
      logName,
    }:
    {
      serviceConfig = {
        UserName = username;
        Program = rcloneBin;
        ProgramArguments = [
          rcloneBin
          "bisync"
          drive
          target
          "--drive-skip-gdocs"
          "--resilient"
          "--create-empty-src-dirs"
          "--fix-case"
          "--slow-hash-sync-only"
          "--config=${userBase}/${username}/.config/rclone/rclone.conf"
        ];
        RunAtLoad = true;
        StartInterval = 300;
        StandardErrorPath = "/tmp/${logName}.log.err";
        StandardOutPath = "/tmp/${logName}.log.out";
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
        launchd.agents = {
          rcloneKeepass = bisyncAgent {
            drive = "drive:KeePass";
            target = keePassDir;
            logName = "rclone-keepass";
          };

          rcloneAtils = bisyncAgent {
            drive = "drive:Atils";
            target = atilsConfigDir;
            logName = "rclone-keepass";
          };

          rcloneWallpapers = bisyncAgent {
            drive = "drive:Wallpapers";
            target = wallpaperDir;
            logName = "rclone-wallpapers";
          };
        };
      }
    ]
  );
}
