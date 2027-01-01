{
  config,
  lib,
  ...
}:
let
  role = "localeAndTime";
in
{
  imports = [
    (import ../../shared-groups/participant.nix {
      inherit role;
      groups = [ ];
    })
  ];

  config = lib.mkIf config.roles.${role}.enable {
    time.timeZone = "America/New_York";

    i18n = {
      defaultLocale = "en_US.UTF-8";

      extraLocaleSettings = {
        LC_ADDRESS = "en_US.UTF-8";
        LC_IDENTIFICATION = "en_US.UTF-8";
        LC_MEASUREMENT = "en_US.UTF-8";
        LC_MONETARY = "en_US.UTF-8";
        LC_NAME = "en_US.UTF-8";
        LC_NUMERIC = "en_US.UTF-8";
        LC_PAPER = "en_US.UTF-8";
        LC_TELEPHONE = "en_US.UTF-8";
        LC_TIME = "en_US.UTF-8";
      };
    };
  };
}
