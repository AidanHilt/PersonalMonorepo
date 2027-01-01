{ lib, ... }:
{
  options = {
    fixedIp = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether the machine configures its address statically.";
    };

    address = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Static address; null when the machine takes one dynamically.";
    };

    mainNetworkInterface = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Interface the machine's own address is configured on.";
    };

    prefixLength = lib.mkOption {
      type = lib.types.nullOr lib.types.int;
      default = null;
      description = "Prefix length of the machine's own address.";
    };

    defaultGateway = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Gateway the machine routes through.";
    };

    nameservers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Resolvers the machine uses, in order.";
    };

    loadBalancerIp = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Address a cluster's load balancer answers on; null when it has none.";
    };
  };
}
