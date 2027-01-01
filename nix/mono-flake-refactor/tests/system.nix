{ lib, sharedGroups }:
let
  inherit (lib)
    mkDefault
    mkForce
    ;

  participant = sharedGroups.systemParticipant;

  evalSystem =
    {
      modules ? [ ],
      machineDir ? "x86_64-linux/fixture-host",
    }:
    lib.evalModules {
      modules = [
        sharedGroups.system
        assertionsOption
      ]
      ++ modules;
      specialArgs = { inherit machineDir; };
    };

  # NixOS and nix-darwin declare `assertions`; a bare evalModules does not.
  assertionsOption = {
    options.assertions = lib.mkOption {
      type = lib.types.listOf lib.types.unspecified;
      default = [ ];
    };
  };

  check =
    name: expected: actual:
    lib.optional (
      expected != actual
    ) "${name}: want ${builtins.toJSON expected}, got ${builtins.toJSON actual}";

  throws =
    name: value:
    lib.optional (builtins.tryEval (builtins.deepSeq value true)).success "${name}: want an evaluation failure, got a value";

  # Isolates a case: an unintended recursion or throw in one case is reported as
  # that case failing instead of aborting the whole fixture.
  case =
    name: checks:
    let
      flat = lib.concatLists checks;
    in
    if (builtins.tryEval (builtins.deepSeq flat true)).success then
      flat
    else
      [ "${name}: evaluation failed" ];

  base = participant {
    role = "universalBase";
    groups = [ "identity" ];
    defaultEnable = true;
  };

  fixedIp = participant {
    role = "fixedIp";
    groups = [ "networking" ];
  };

  netA = participant {
    role = "netA";
    groups = [ "networking" ];
  };

  netB = participant {
    role = "netB";
    groups = [ "networking" ];
  };

  bootstrap = participant {
    role = "bootstrap";
    groups = [ "identity" ];
    defaultEnable = true;
  };

  defaults = evalSystem {
    modules = [
      base
      { roles.universalBase.identity.username = "fixture-user"; }
    ];
  };

  darwinDefaults = evalSystem {
    machineDir = "aarch64-darwin/fixture-mac";
    modules = [ base ];
  };

  contributed = evalSystem {
    modules = [
      fixedIp
      {
        roles.fixedIp = {
          enable = true;
          networking.address = "192.0.2.10";
        };
        machine.networking = {
          prefixLength = 24;
          defaultGateway = "192.0.2.1";
        };
      }
    ];
  };

  listed = evalSystem {
    modules = [
      netA
      netB
      {
        roles.netA = {
          enable = true;
          networking.nameservers = [ "192.0.2.53" ];
        };
        roles.netB = {
          enable = true;
          networking.nameservers = [ "192.0.2.54" ];
        };
      }
    ];
  };

  fieldPriority = evalSystem {
    modules = [
      netA
      netB
      {
        roles.netA = {
          enable = true;
          networking = {
            address = mkDefault "192.0.2.7";
            nameservers = [ "192.0.2.53" ];
          };
        };
        roles.netB = {
          enable = true;
          networking = {
            address = "192.0.2.8";
            nameservers = mkForce [ "192.0.2.54" ];
          };
        };
      }
    ];
  };

  groupPriority = evalSystem {
    modules = [
      netA
      netB
      {
        roles.netA = {
          enable = true;
          networking = mkForce { address = "192.0.2.5"; };
        };
        roles.netB = {
          enable = true;
          networking = {
            address = "192.0.2.6";
            defaultGateway = "192.0.2.1";
          };
        };
        machine.networking.fixedIp = mkDefault false;
      }
    ];
  };

  groupDefault = evalSystem {
    modules = [
      netA
      netB
      {
        roles.netA = {
          enable = true;
          networking = mkDefault { address = "192.0.2.7"; };
        };
        roles.netB = {
          enable = true;
          networking.defaultGateway = "192.0.2.1";
        };
      }
    ];
  };

  conflicted = evalSystem {
    modules = [
      netA
      netB
      {
        roles.netA = {
          enable = true;
          networking.address = "192.0.2.1";
        };
        roles.netB = {
          enable = true;
          networking.address = "192.0.2.2";
        };
      }
    ];
  };

  disabled = evalSystem {
    modules = [
      netA
      netB
      {
        roles.netA.networking.address = "192.0.2.9";
        roles.netB.enable = true;
      }
    ];
  };

  unparticipated = evalSystem {
    modules = [
      netA
      { machine.networking.address = "192.0.2.9"; }
    ];
  };

  mistyped = evalSystem {
    modules = [
      fixedIp
      {
        roles.fixedIp.enable = true;
        machine.networking.prefixLength = "24";
      }
    ];
  };

  unknownField = evalSystem {
    modules = [
      base
      { machine.identity.bogus = 1; }
    ];
  };

  unknownGroup = evalSystem {
    modules = [
      (participant {
        role = "bogus";
        groups = [ "nope" ];
      })
    ];
  };

  bootstrapped = evalSystem { modules = [ bootstrap ]; };

  chained = evalSystem {
    modules = [
      base
      ({ config, ... }: {
        options.probe = lib.mkOption { type = lib.types.str; };
        config.probe = config.roles.universalBase.identity.hostname;
      })
    ];
  };

  problems =
    case "defaults" [
      (check "hostname is the machine directory name" "fixture-host"
        defaults.config.machine.identity.hostname
      )
      (check "userBase is /home off Darwin" "/home" defaults.config.machine.identity.userBase)
      (check "workMachine defaults false" false defaults.config.machine.identity.workMachine)
      (check "hashedPassword is absent" null defaults.config.machine.identity.hashedPassword)
      (check "a role-local username reaches the shared path" "fixture-user"
        defaults.config.machine.identity.username
      )
      (check "readback equals the shared path" defaults.config.machine.identity
        defaults.config.roles.universalBase.identity
      )
    ]
    ++ case "darwin-defaults" [
      (check "userBase is /Users on a Darwin machine directory" "/Users"
        darwinDefaults.config.machine.identity.userBase
      )
      (check "hostname is the Darwin machine directory name" "fixture-mac"
        darwinDefaults.config.machine.identity.hostname
      )
    ]
    ++ case "contributions" [
      (check "a role-local address reaches the shared path" "192.0.2.10"
        contributed.config.machine.networking.address
      )
      (check "a direct prefix reaches every participating path" 24
        contributed.config.roles.fixedIp.networking.prefixLength
      )
      (check "a direct gateway reaches every participating path" "192.0.2.1"
        contributed.config.roles.fixedIp.networking.defaultGateway
      )
      (check "readback equals the shared path" contributed.config.machine.networking
        contributed.config.roles.fixedIp.networking
      )
      (check "an untouched field keeps its schema default" false
        contributed.config.machine.networking.fixedIp
      )
    ]
    ++ case "lists" [
      (check "both participants' entries merge" [ "192.0.2.53" "192.0.2.54" ] (
        lib.sort (a: b: a < b) listed.config.machine.networking.nameservers
      ))
      (check "a field mkForce replaces lower-priority entries" [
        "192.0.2.54"
      ] fieldPriority.config.machine.networking.nameservers)
    ]
    ++ case "field-priority" [
      (check "a plain field beats mkDefault" "192.0.2.8" fieldPriority.config.machine.networking.address)
    ]
    ++ case "group-priority" [
      (check "a whole-group mkForce beats other contributions" "192.0.2.5"
        groupPriority.config.machine.networking.address
      )
      (check "a whole-group mkForce suppresses lower-priority group definitions" null
        groupPriority.config.machine.networking.defaultGateway
      )
      (check "a whole-group mkForce keeps schema defaults" false
        groupPriority.config.machine.networking.fixedIp
      )
      (check "a whole-group mkDefault loses to a contribution" null
        groupDefault.config.machine.networking.address
      )
      (check "a whole-group mkDefault does not suppress another field" "192.0.2.1"
        groupDefault.config.machine.networking.defaultGateway
      )
      (check "readback follows the merged value" groupPriority.config.machine.networking
        groupPriority.config.roles.netB.networking
      )
    ]
    ++ case "conflicts" [
      (throws "two enabled roles defining one scalar fail" conflicted.config.machine.networking.address)
    ]
    ++ case "disabled" [
      (check "a disabled role's contribution does not flow" null
        disabled.config.machine.networking.address
      )
    ]
    ++ case "unparticipated" [
      (throws "configuring a group with no enabled participant fails" unparticipated.config.machine.networking)
      (check "the failure is also an assertion" true (
        lib.any (
          entry: !entry.assertion && lib.hasInfix "machine.networking" entry.message
        ) unparticipated.config.assertions
      ))
    ]
    ++ case "types" [
      (throws "a mistyped shared field fails" mistyped.config.machine.networking.prefixLength)
      (throws "an unknown shared field fails" unknownField.config.machine.identity)
      (throws "registering an unknown group fails" unknownGroup.config.machine)
    ]
    ++ case "bootstrap" [
      (check "identity defaults evaluate without a username" "fixture-host"
        bootstrapped.config.machine.identity.hostname
      )
      (throws "username is required only where it is read" bootstrapped.config.machine.identity.username)
    ]
    ++ case "recursion" [
      (check "a definition reading a group readback evaluates" "fixture-host" chained.config.probe)
      (check "role enablement is a plain value, not a group read" true
        chained.config.roles.universalBase.enable
      )
    ];
in
{
  inherit problems;
  cases = [
    "defaults"
    "darwin-defaults"
    "contributions"
    "lists"
    "field-priority"
    "group-priority"
    "conflicts"
    "disabled"
    "unparticipated"
    "types"
    "bootstrap"
    "recursion"
  ];
}
