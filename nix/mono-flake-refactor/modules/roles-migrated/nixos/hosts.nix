{
  config,
  lib,
  ...
}:
let
  role = "hosts";

  dnsConstants = import ../universal/_hosts.nix;
in
{
  imports = [
    (import ../../shared-groups/participant.nix {
      inherit role;
      groups = [ ];
    })
  ];

  config = lib.mkIf config.roles.${role}.enable {
    networking.hosts = dnsConstants.dnsHosts;
  };
}
