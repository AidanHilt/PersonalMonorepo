{ hostname, userBase }:
{ lib, ... }:
{
  options = {
    hostname = lib.mkOption {
      type = lib.types.str;
      default = hostname;
      description = "Name the host roles give this machine.";
    };

    username = lib.mkOption {
      type = lib.types.str;
      description = "Primary user name. Required only where a role creates that user, never on bootstrap images.";
    };

    userBase = lib.mkOption {
      type = lib.types.str;
      default = userBase;
      description = "Directory the primary user's home directory sits in.";
    };

    hashedPassword = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Password hash of the primary user; null when unspecified.";
    };

    workMachine = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether this machine is a work-managed one.";
    };
  };
}
