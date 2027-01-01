{ username }:
{
  users.users.pi = {
    group = "pi";
    isSystemUser = true;
  };

  systemd.tmpfiles.rules = [
    "d /var/lib/pi 0750 pi pi - -"
  ];

  security.sudo.extraRules = [
    {
      users = [ username ];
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
