{
  pkgs,
  machine-config,
  lib,
  ...
}:

let
  wallpaperDir =
    machine-config.rcloneSync.wallpaperDir
      or "${machine-config.userBase}/${machine-config.username}/Wallpapers";
  keePassDir =
    machine-config.rcloneSync.keePassDir
      or "${machine-config.userBase}/${machine-config.username}/KeePass";
  atilsConfigDir =
    machine-config.rcloneSync.atilsConfigDir
      or "${machine-config.userBase}/${machine-config.username}/.atils";

  syncAtilsConfigDir = pkgs.writeShellScriptBin "sync-atils-config" ''
    rclone bisync drive:Atils $ATILS_CONFIG_DIRECTORY/contexts --drive-skip-gdocs --resilient --create-empty-src-dirs --fix-case --slow-hash-sync-only --resync
  '';

  syncWallpapers = pkgs.writeShellScriptBin "sync-wallpapers" ''
    rclone bisync drive:Wallpapers $WALLPAPER_DIR --drive-skip-gdocs --resilient --create-empty-src-dirs --fix-case --slow-hash-sync-only --resync
  '';

  syncKeepass = pkgs.writeShellScriptBin "sync-keepass" ''
    rclone bisync drive:KeePass $KEEPASS_DIR --drive-skip-gdocs --resilient --create-empty-src-dirs --fix-case --slow-hash-sync-only --resync
  '';

  syncDownloadAll = pkgs.writeShellScriptBin "sync-download-all" ''
    mkdir $WALLPAPER_DIR
    mkdir $KEEPASS_DIR

    sync-wallpapers
    sync-keepass
  '';
in

{
  inherit wallpaperDir;
  inherit keePassDir;

  inherit syncAtilsConfigDir;

  syncWallpapers = pkgs.writeShellScriptBin "sync-wallpapers" ''
    rclone bisync drive:Wallpapers $WALLPAPER_DIR --drive-skip-gdocs --resilient --create-empty-src-dirs --fix-case --slow-hash-sync-only --resync
  '';

  syncKeepass = pkgs.writeShellScriptBin "sync-keepass" ''
    rclone bisync drive:KeePass $KEEPASS_DIR --drive-skip-gdocs --resilient --create-empty-src-dirs --fix-case --slow-hash-sync-only --resync
  '';

  syncDownloadAll = pkgs.writeShellScriptBin "sync-download-all" ''
    mkdir $WALLPAPER_DIR
    mkdir $KEEPASS_DIR

    sync-wallpapers
    sync-keepass
  '';

  environmentVariables = {
    WALLPAPER_DIR = wallpaperDir;
    KEEPASS_DIR = keePassDir;
  };
}
