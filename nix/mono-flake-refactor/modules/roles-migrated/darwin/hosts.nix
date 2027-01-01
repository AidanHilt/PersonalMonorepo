{
  config,
  lib,
  pkgs,
  ...
}:
let
  role = "hosts";

  dnsConstants = import ../universal/_hosts.nix;

  dnsmasqAddresses = lib.listToAttrs (
    lib.flatten (
      lib.mapAttrsToList (
        ip: hostnames:
        map (hostname: {
          name = hostname;
          value = ip;
        }) hostnames
      ) dnsConstants.dnsHosts
    )
  );

  addressArgs = lib.concatStringsSep " " (
    lib.concatLists (
      lib.mapAttrsToList (
        ip: domains: map (domain: "--address=/${lib.strings.removePrefix "*." domain}/${ip}") domains
      ) dnsConstants.dnsHosts
    )
  );
in
{
  imports = [
    (import ../../shared-groups/participant.nix {
      inherit role;
      groups = [ ];
    })
  ];

  config = lib.mkIf config.roles.${role}.enable {
    environment = {
      systemPackages = [ pkgs.dnsmasq ];

      etc = builtins.listToAttrs (
        builtins.map (domain: {
          name = "resolver/${lib.strings.removePrefix "*." domain}";
          value = {
            enable = true;
            text = ''
              port 53
              nameserver 127.0.0.1
            '';
          };
        }) (builtins.attrNames dnsmasqAddresses)
      );
    };

    launchd.daemons.dnsmasq = {
      serviceConfig = {
        WorkingDirectory = "/var/empty";
        Program = "/bin/sh";
        ProgramArguments = [
          "/bin/sh"
          "-c"
          ''
            while [ ! -x "${pkgs.dnsmasq}/bin/dnsmasq" ]; do
              sleep 5
            done
            exec "${pkgs.dnsmasq}/bin/dnsmasq" --listen-address=127.0.0.1 --port=53 --keep-in-foreground ${addressArgs}
          ''
        ];
        KeepAlive = true;
        RunAtLoad = true;
        ThrottleInterval = 30;
      };
    };
  };
}
