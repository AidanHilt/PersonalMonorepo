# NixOS-only half of the `pi` user (see
# ../universal/_pi-user.nix for the platform-agnostic part, and why the
# split exists). Imported only by ./linux-universal.nix.
{ machine-config, ... }:

{
  users.users.pi = {
    group = "pi";
    isSystemUser = true;
  };

  # /var/lib/pi: pi's home directory and all per-run sandbox state.
  systemd.tmpfiles.rules = [
    "d /var/lib/pi 0750 pi pi - -"
  ];

  security.sudo.extraRules = [
    {
      users = [ machine-config.username ];
      runAs = "pi";
      commands = [
        {
          command = "ALL";
          options = [
            "NOPASSWD"
            "SETENV"
          ];
        }
      ];
    }
  ];
}
