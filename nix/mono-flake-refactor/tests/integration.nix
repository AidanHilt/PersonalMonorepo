{
  lib,
  darwin,
  homeManager,
  sharedGroups,
}:
let
  inherit (lib)
    mkForce
    ;

  participant = sharedGroups.systemParticipant;
  inherit (sharedGroups) homeManagerParticipant;

  check =
    name: expected: actual:
    lib.optional (
      expected != actual
    ) "${name}: want ${builtins.toJSON expected}, got ${builtins.toJSON actual}";

  throws =
    name: value:
    lib.optional (builtins.tryEval (builtins.deepSeq value true)).success "${name}: want an evaluation failure, got a value";

  # Wired the way a migrated host wires it: system roles beside Home Manager
  # roles, with the merged machine group handed over as one extraSpecialArg.
  host =
    {
      homeDirectory,
      systemRolesEnabled ? true,
      homeRolesEnabled ? true,
      homeHostname ? mkForce "hm-host",
    }:
    { config, ... }:
    {
      imports = [
        sharedGroups.system
        (participant {
          role = "universalBase";
          groups = [ "identity" ];
          defaultEnable = true;
        })
        (participant {
          role = "fixedIp";
          groups = [ "networking" ];
          defaultEnable = true;
        })
      ];

      roles = {
        universalBase.enable = systemRolesEnabled;
        fixedIp.enable = systemRolesEnabled;
      };

      home-manager = {
        useGlobalPkgs = true;
        extraSpecialArgs.sharedGroups = {
          values = config.machine;
        };
        sharedModules = [
          sharedGroups.homeManager
          (homeManagerParticipant {
            role = "firefoxRole";
            groups = [ "identity" ];
          })
          (homeManagerParticipant {
            role = "terminalRole";
            groups = [ "networking" ];
          })
        ];
        users.tester = {
          home = {
            username = "tester";
            inherit homeDirectory;
            stateVersion = "26.05";
          };
          roles = {
            firefoxRole = {
              enable = homeRolesEnabled;
              identity = {
                workMachine = true;
              }
              // lib.optionalAttrs (homeHostname != null) {
                hostname = homeHostname;
              };
            };
            terminalRole = {
              enable = homeRolesEnabled;
              networking = {
                defaultGateway = "192.0.2.1";
                nameservers = [ "192.0.2.53" ];
              };
            };
          };
        };
      };

      users.users.tester.home = homeDirectory;

      machine = {
        identity.username = "tester";
        networking = {
          address = "192.0.2.10";
          nameservers = [ "192.0.2.54" ];
        };
      };
      system.stateVersion = "26.05";
    };

  nixos =
    { machineDir, modules }:
    lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        homeManager.nixosModules.home-manager
        { _module.args.machineDir = machineDir; }
      ]
      ++ modules;
    };

  nixosHost = nixos {
    machineDir = "x86_64-linux/fixture-host";
    modules = [ (host { homeDirectory = "/home/tester"; }) ];
  };

  nixosHomeManagerOnly = nixos {
    machineDir = "x86_64-linux/fixture-host";
    modules = [
      (host {
        homeDirectory = "/home/tester";
        systemRolesEnabled = false;
      })
    ];
  };

  nixosNoParticipant = nixos {
    machineDir = "x86_64-linux/fixture-host";
    modules = [
      (host {
        homeDirectory = "/home/tester";
        systemRolesEnabled = false;
        homeRolesEnabled = false;
      })
      { machine.identity.hostname = "explicit-host"; }
    ];
  };

  nixosBoundaryConflict = nixos {
    machineDir = "x86_64-linux/fixture-host";
    modules = [
      (host { homeDirectory = "/home/tester"; })
      { home-manager.users.tester.roles.terminalRole.networking.address = "192.0.2.99"; }
    ];
  };

  darwinHost = darwin.lib.darwinSystem {
    system = "aarch64-darwin";
    modules = [
      homeManager.darwinModules.home-manager
      { _module.args.machineDir = "aarch64-darwin/fixture-mac"; }
      (host {
        homeDirectory = "/Users/tester";
        homeHostname = null;
      })
    ];
  };

  home = config: config.home-manager.users.tester;

  case =
    name: checks:
    let
      flat = lib.concatLists checks;
    in
    if (builtins.tryEval (builtins.deepSeq flat true)).success then
      flat
    else
      [ "${name}: evaluation failed" ];
in
{
  problems =
    case "nixos-home-manager-contributions" [
      (check "a Home Manager contribution reaches the system group" true
        nixosHost.config.machine.identity.workMachine
      )
      (check "a Home Manager networking contribution reaches the system group" "192.0.2.1"
        nixosHost.config.machine.networking.defaultGateway
      )
      (check "a direct contribution reaches the shared group" "192.0.2.10"
        nixosHost.config.machine.networking.address
      )
      (check "a Home Manager list contribution merges with the system's" [
        "192.0.2.53"
        "192.0.2.54"
      ] (lib.sort (a: b: a < b) nixosHost.config.machine.networking.nameservers))
      (check "a Home Manager field mkForce beats the group default" "hm-host"
        nixosHost.config.machine.identity.hostname
      )
      (check "option checking stays enabled" true nixosHost._module.check)
    ]
    ++ case "nixos-home-manager-readback" [
      (check "a Home Manager role reads the merged group" nixosHost.config.machine.identity
        (home nixosHost.config).roles.firefoxRole.identity
      )
      (check "a Home Manager role reads a forced field" "hm-host"
        (home nixosHost.config).roles.firefoxRole.identity.hostname
      )
      (check "a Home Manager role reads another participant's field" "192.0.2.10"
        (home nixosHost.config).roles.terminalRole.networking.address
      )
      (check "a Home Manager role reads the merged list" [
        "192.0.2.53"
        "192.0.2.54"
      ] (lib.sort (a: b: a < b) (home nixosHost.config).roles.terminalRole.networking.nameservers))
      (check "a system role reads the merged group including Home Manager contributions" true
        nixosHost.config.roles.universalBase.identity.workMachine
      )
    ]
    ++ case "nixos-home-manager-only-activation" [
      (check "a Home Manager-only participant activates the group" "hm-host"
        nixosHomeManagerOnly.config.machine.identity.hostname
      )
      (check "a Home Manager-only participant keeps group defaults" "/home"
        nixosHomeManagerOnly.config.machine.identity.userBase
      )
    ]
    ++ case "nixos-no-enabled-participant" [
      (throws "no enabled participant with a configured group fails" nixosNoParticipant.config.machine.identity)
      (check "that failure is also an assertion" true (
        lib.any (
          entry: !entry.assertion && lib.hasInfix "machine.identity" entry.message
        ) nixosNoParticipant.config.assertions
      ))
    ]
    ++ case "nixos-boundary-conflict" [
      (throws "a Home Manager contribution conflicting with the system's fails" nixosBoundaryConflict.config.machine.networking.address)
    ]
    ++ case "darwin-home-manager" [
      (check "a Home Manager contribution reaches the system group" true
        darwinHost.config.machine.identity.workMachine
      )
      (check "the identity default reaches the system group" "fixture-mac"
        darwinHost.config.machine.identity.hostname
      )
      (check "a Home Manager role reads the merged group" darwinHost.config.machine.identity
        (home darwinHost.config).roles.firefoxRole.identity
      )
      (check "the Darwin userBase default reaches Home Manager" "/Users"
        (home darwinHost.config).roles.firefoxRole.identity.userBase
      )
      (check "option checking stays enabled" true darwinHost._module.check)
    ];
  cases = [
    "nixos-home-manager-contributions"
    "nixos-home-manager-readback"
    "nixos-home-manager-only-activation"
    "nixos-no-enabled-participant"
    "nixos-boundary-conflict"
    "darwin-home-manager"
  ];
}
