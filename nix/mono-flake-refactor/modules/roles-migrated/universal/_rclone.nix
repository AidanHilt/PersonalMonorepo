{
  lib,
  pkgs,
  userBase,
  username,
  constants,
}:
{
  environment = {
    systemPackages = [
      constants.syncAtilsConfigDir
      constants.syncDownloadAll
      constants.syncKeepass
      constants.syncWallpapers

      pkgs.rclone
    ];

    variables = constants.environmentVariables;
  };

  age.secrets.rclone-config = {
    file = ../../../secrets/rclone-config.age;
    path = "${userBase}/${username}/.config/rclone/rclone.conf";
    owner = username;
    group = lib.mkIf (!pkgs.stdenv.hostPlatform.isDarwin) username;
    mode = "400";
    symlink = false;
  };
}
