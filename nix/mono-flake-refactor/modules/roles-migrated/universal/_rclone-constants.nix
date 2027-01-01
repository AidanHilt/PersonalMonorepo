{
  pkgs,
  wallpaperDir,
  keePassDir,
  atilsConfigDir,
}:
let
  bisyncFlags = "--drive-skip-gdocs --resilient --create-empty-src-dirs --fix-case --slow-hash-sync-only --resync";

  syncAtilsConfigDir = pkgs.writeShellScriptBin "sync-atils-config" ''
    rclone bisync drive:Atils $ATILS_CONFIG_DIRECTORY/contexts ${bisyncFlags}
  '';

  syncWallpapers = pkgs.writeShellScriptBin "sync-wallpapers" ''
    rclone bisync drive:Wallpapers $WALLPAPER_DIR ${bisyncFlags}
  '';

  syncKeepass = pkgs.writeShellScriptBin "sync-keepass" ''
    rclone bisync drive:KeePass $KEEPASS_DIR ${bisyncFlags}
  '';

  syncDownloadAll = pkgs.writeShellScriptBin "sync-download-all" ''
    mkdir $WALLPAPER_DIR
    mkdir $KEEPASS_DIR

    sync-wallpapers
    sync-keepass
  '';
in
{
  inherit
    wallpaperDir
    keePassDir
    atilsConfigDir
    syncAtilsConfigDir
    syncWallpapers
    syncKeepass
    syncDownloadAll
    ;

  environmentVariables = {
    WALLPAPER_DIR = wallpaperDir;
    KEEPASS_DIR = keePassDir;
  };
}
