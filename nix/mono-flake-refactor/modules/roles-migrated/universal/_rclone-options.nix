{
  lib,
  ...
}:
{
  options.roles.rclone = {
    wallpaperDir = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Directory wallpapers sync into; defaults to Wallpapers under the primary user's home.";
    };

    keePassDir = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Directory the KeePass database syncs into; defaults to KeePass under the primary user's home.";
    };

    atilsConfigDir = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Directory .atils syncs into; defaults to .atils under the primary user's home.";
    };
  };
}
