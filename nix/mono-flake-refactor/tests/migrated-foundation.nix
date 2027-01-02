{
  lib,
  pkgs,
  inputs,
  homeManager,
  darwin,
  sharedGroups,
  root,
  monoLib,
  ...
}:
let
  fixtures = import ./migrated-foundation-fixtures.nix {
    inherit
      lib
      inputs
      homeManager
      sharedGroups
      root
      monoLib
      darwin
      ;
  };

  inherit (fixtures)
    check
    throws
    case
    universal
    nixosRole
    darwinRole
    nixosSharedRoles
    mkNixos
    mkDarwin
    homeModuleProbe
    ;

  caskNames = config: map (cask: cask.name or cask) config.homebrew.casks;

  nixosDefaults = mkNixos {
    modules = nixosSharedRoles ++ [
      { machine.identity.username = "fixture-user"; }
    ];
  };

  nixosDisabled = mkNixos {
    modules = nixosSharedRoles ++ [
      {
        roles = {
          universalBase.enable = false;
          linuxUniversal.enable = false;
          localeAndTime.enable = true;
        };
      }
    ];
  };

  nixosFoundation = mkNixos {
    modules = nixosSharedRoles ++ [
      {
        machine.identity = {
          username = "fixture-user";
          hashedPassword = "fixture-hash";
          workMachine = true;
        };

        roles = {
          linuxUniversal.enable = true;
          hosts.enable = true;
          localeAndTime.enable = true;
          vscodeServer.enable = true;
          developmentMachine.enable = true;
          kubernetesAdmin.enable = true;
          personalDevelopment.enable = true;
          ttrpgs.enable = true;
          rclone = {
            enable = true;
            wallpaperDir = "/tmp/fixture-wallpapers";
          };
        };
      }
    ];
  };

  nixosDevelopmentOnly = mkNixos {
    modules = [
      (universal "universal-base")
      (universal "development-machine")
      (universal "kubernetes-admin")
      {
        machine.identity.username = "fixture-user";
        roles.developmentMachine.enable = true;
      }
    ];
  };

  nixosHomeManager = mkNixos {
    modules = [
      (universal "universal-base")
      { machine.identity.username = "fixture-user"; }
      (
        { config, pkgs, ... }:
        import (universal "_home-manager") {
          inherit
            inputs
            monoLib
            pkgs
            ;
          globals = { };
          machine-config = { };
          username = "fixture-user";
          homeModule = homeModuleProbe;
          inherit (config) machine;
        }
      )
    ];
  };

  darwinDefaults = mkDarwin {
    modules = [
      (universal "universal-base")
      (darwinRole "darwin-universal")
      (darwinRole "personal")
      (darwinRole "work")
      (darwinRole "hosts")
      (darwinRole "rclone")
      { machine.identity.username = "fixture-user"; }
    ];
  };

  darwinFoundation = mkDarwin {
    modules = [
      (universal "universal-base")
      (universal "development-machine")
      (universal "kubernetes-admin")
      (universal "personal-development")
      (universal "ttrpgs")
      (darwinRole "darwin-universal")
      (darwinRole "personal")
      (darwinRole "work")
      (darwinRole "hosts")
      (darwinRole "rclone")
      {
        machine.identity.username = "fixture-user";

        roles = {
          darwinUniversal.enable = true;
          darwinPersonal.enable = true;
          darwinWork.enable = true;
          hosts.enable = true;
          rclone.enable = true;
        };
      }
    ];
  };

  nixosCopiedPiUser = mkNixos {
    modules = [
      (
        { pkgs, pkgs-unstable, ... }:
        import (root + "/modules/roles/universal/_pi-user.nix") {
          inherit pkgs pkgs-unstable;
          machine-config = {
            username = "fixture-user";
          };
        }
      )
    ];
  };

  darwinOptOut = mkDarwin {
    modules = [
      (universal "universal-base")
      (darwinRole "darwin-universal")
      {
        machine.identity.username = "fixture-user";
        roles.darwinUniversal.enable = false;
      }
    ];
  };

  darwinLegacyPersonal = mkDarwin {
    modules = [
      (
        {
          inputs,
          globals,
          lib,
          pkgs,
          ...
        }:
        import (root + "/modules/roles/darwin/personal.nix") {
          inherit
            inputs
            globals
            lib
            pkgs
            ;
          machine-config = {
            userBase = "/Users";
            username = "fixture-user";
          };
        }
      )
    ];
  };
in
{
  problems =
    case "role-defaults" [
      (check "the universal foundation is on by default" true
        nixosDefaults.config.roles.universalBase.enable
      )
      (check "the platform foundation is on by default" true
        nixosDefaults.config.roles.linuxUniversal.enable
      )
      (check "the default-on platform role applies its config" true
        nixosDefaults.config.users.users.fixture-user.isNormalUser
      )
      (check "a non-foundation role stays off by default" false nixosDefaults.config.roles.rclone.enable)
      (check "a shared-group-free role stays off by default" false
        nixosDefaults.config.roles.ttrpgs.enable
      )
      (check "the Darwin flavor roles stay off by default" false (
        darwinDefaults.config.roles.darwinPersonal.enable
        || darwinDefaults.config.roles.darwinWork.enable
        || darwinDefaults.config.roles.hosts.enable
      ))
      (check "the Darwin foundation also defaults on" true
        darwinDefaults.config.roles.universalBase.enable
      )
      (check "the Darwin platform foundation is on by default" true
        darwinDefaults.config.roles.darwinUniversal.enable
      )
      (check "the default-on Darwin platform role applies its config" "fixture-user"
        darwinDefaults.config.system.primaryUser
      )
      (check "option checking stays enabled" true nixosDefaults._module.check)
    ]
    ++ case "disabled-roles-inert" [
      (check "a shared-group-free role applies config only when enabled" "America/New_York"
        nixosDisabled.config.time.timeZone
      )
      (check "a disabled role applies nothing" false nixosDisabled.config.programs.nix-ld.enable)
      (check "a disabled role declares no secret" false (
        nixosDisabled.config.age.secrets ? rclone-config
      ))
      (throws "an inactive identity group is not readable" nixosDisabled.config.machine.identity.hostname)
      (check "an explicitly disabled platform role creates no user group" false (
        nixosDisabled.config.users.groups ? fixture-user
      ))
      (check "an explicitly disabled platform role creates no user" false (
        nixosDisabled.config.users.users ? fixture-user
      ))
      (check "a disabled foundation wires no Home Manager user" false (
        nixosDefaults.config.home-manager.users ? fixture-user
      ))
    ]
    ++ case "universal-base" [
      (check "hostname defaults to the machine directory name" "fixture-host"
        nixosFoundation.config.networking.hostName
      )
      (check "the primary user's home comes from identity" "/home/fixture-user"
        nixosFoundation.config.users.users.fixture-user.home
      )
      (check "the primary user gets the shared SSH keys" 3 (
        builtins.length nixosFoundation.config.users.users.fixture-user.openssh.authorizedKeys.keys
      ))
      (check "flake settings are configured" [
        "nix-command"
        "flakes"
      ] nixosFoundation.config.nix.settings.experimental-features)
      (check "channels are disabled" false nixosFoundation.config.nix.channel.enable)
      (check "the sandbox user exists" 10001 nixosFoundation.config.users.users.pi.uid)
      (check "the sandbox group lists the primary user and the sandbox user" [
        "fixture-user"
        "pi"
      ] nixosFoundation.config.users.groups.pi.members)
      (check "the sandbox group keeps its gid" 10001 nixosFoundation.config.users.groups.pi.gid)
      (check "the update command is a script package" "update"
        (builtins.head (import (universal "_update") { inherit pkgs; }).environment.systemPackages).name
      )
    ]
    ++ case "linux-universal" [
      (check "the primary user is a normal user" true
        nixosFoundation.config.users.users.fixture-user.isNormalUser
      )
      (check "the primary user's group is created" true (
        nixosFoundation.config.users.groups ? fixture-user
      ))
      (check "the hashed password reaches the user" "fixture-hash"
        nixosFoundation.config.users.users.fixture-user.hashedPassword
      )
      (check "the primary user joins wheel" true (
        lib.elem "wheel" nixosFoundation.config.users.users.fixture-user.extraGroups
      ))
      (check "stateVersion keeps the live platform value" "25.05"
        nixosFoundation.config.system.stateVersion
      )
      (check "zsh is enabled" true nixosFoundation.config.programs.zsh.enable)
      (check "openssh is enabled" true nixosFoundation.config.services.openssh.enable)
      (check "the sandbox user is a system user" true nixosFoundation.config.users.users.pi.isSystemUser)
      (check "the sandbox home is provisioned" true (
        lib.elem "d /var/lib/pi 0750 pi pi - -" nixosFoundation.config.systemd.tmpfiles.rules
      ))
      (check "the primary user may run commands as the sandbox user" true (
        lib.any (
          rule: lib.elem "fixture-user" rule.users && rule.runAs == "pi"
        ) nixosFoundation.config.security.sudo.extraRules
      ))
    ]
    ++ case "nixos-roles" [
      (check "the DNS hosts are installed" [
        "big-boi-desktop.lan"
      ] nixosFoundation.config.networking.hosts."192.168.86.40")
      (check "the time zone is set" "America/New_York" nixosFoundation.config.time.timeZone)
      (check "the locale is set" "en_US.UTF-8" nixosFoundation.config.i18n.defaultLocale)
      (check "every locale category is set" 9 (
        builtins.length (builtins.attrNames nixosFoundation.config.i18n.extraLocaleSettings)
      ))
      (check "the VSCode server loader is enabled" true nixosFoundation.config.programs.nix-ld.enable)
      (check "the monorepo location variable is set" "/home/fixture-user/PersonalMonorepo"
        nixosFoundation.config.environment.variables.PERSONAL_MONOREPO_LOCATION
      )
      (check "the Helm directory variable is set"
        "/home/fixture-user/PersonalMonorepo/kubernetes/helm-charts"
        nixosFoundation.config.environment.variables.ATILS_HELM_DIR
      )
      (check "the kubeconfig secret is owned by the primary user" "fixture-user"
        nixosFoundation.config.age.secrets.kubeconfig.owner
      )
      (check "the llama-server token is owned by the primary user" "fixture-user"
        nixosFoundation.config.age.secrets.llama-server-key.owner
      )
      (check "the GitHub token reaches nix's extra options" true (
        lib.hasInfix "/run/agenix/github-token" nixosFoundation.config.nix.extraOptions
      ))
    ]
    ++ case "copied-pi-user-role" [
      (check "the copied universal role lists the primary user and the sandbox user" [
        "fixture-user"
        "pi"
      ] nixosCopiedPiUser.config.users.groups.pi.members)
      (check "the copied universal role keeps the sandbox gid" 10001
        nixosCopiedPiUser.config.users.groups.pi.gid
      )
    ]
    ++ case "nixos-role-independence" [
      (check "an enabled role does not enable the role it used to import" false
        nixosDevelopmentOnly.config.roles.kubernetesAdmin.enable
      )
      (check "the enabled role applies its own config" "/home/fixture-user/PersonalMonorepo"
        nixosDevelopmentOnly.config.environment.variables.PERSONAL_MONOREPO_LOCATION
      )
      (check "the unenabled role declares no secret" false (
        nixosDevelopmentOnly.config.age.secrets ? kubeconfig
      ))
    ]
    ++ case "nixos-rclone" [
      (check "the rclone config secret lands in the primary user's home"
        "/home/fixture-user/.config/rclone/rclone.conf"
        nixosFoundation.config.age.secrets.rclone-config.path
      )
      (check "the secret belongs to the primary user's group off Darwin" "fixture-user"
        nixosFoundation.config.age.secrets.rclone-config.group
      )
      (check "the secret is copied rather than symlinked" false
        nixosFoundation.config.age.secrets.rclone-config.symlink
      )
      (check "a role-local directory option overrides the default" "/tmp/fixture-wallpapers"
        nixosFoundation.config.environment.variables.WALLPAPER_DIR
      )
      (check "an untouched directory option keeps the home default" "/home/fixture-user/KeePass"
        nixosFoundation.config.environment.variables.KEEPASS_DIR
      )
      (check "the sync timer recurs" "5m"
        nixosFoundation.config.systemd.timers.wallpaper-sync.timerConfig.OnUnitActiveSec
      )
      (check "the sync service runs as root" "root"
        nixosFoundation.config.systemd.services.wallpaper-sync.serviceConfig.User
      )
      (check "the sync service reads the primary user's rclone config" true (
        lib.hasInfix "--config /home/fixture-user/.config/rclone/rclone.conf" nixosFoundation.config.systemd.services.keepass-sync.script
      ))
    ]
    ++ case "shared-groups-participation" [
      (check "a participating role reads the merged identity group" "fixture-user"
        nixosFoundation.config.roles.rclone.identity.username
      )
      (check "every participating path reads the same identity group"
        nixosFoundation.config.machine.identity
        nixosFoundation.config.roles.developmentMachine.identity
      )
      (check "a host contribution reaches every participant" true
        nixosFoundation.config.roles.kubernetesAdmin.identity.workMachine
      )
      (check "the Darwin platform default reaches the group" "/Users"
        darwinDefaults.config.roles.universalBase.identity.userBase
      )
    ]
    ++ case "home-manager-wiring" [
      (check "Home Manager uses the global package set" true
        nixosHomeManager.config.home-manager.useGlobalPkgs
      )
      (check "Home Manager backups keep the flake's extension" "bak"
        nixosHomeManager.config.home-manager.backupFileExtension
      )
      (check "the primary user is the Home Manager user" "fixture-user"
        nixosHomeManager.config.home-manager.users.fixture-user.home.username
      )
      (check "the home module arrives with the shared group values" "fixture-host"
        nixosHomeManager.config.home-manager.users.fixture-user.home.sessionVariables.probe-hostname
      )
    ]
    ++ case "darwin-foundation" [
      (check "the primary user's home is under /Users" "/Users/fixture-user"
        darwinFoundation.config.users.users.fixture-user.home
      )
      (check "the machine hostname comes from the machine directory" "fixture-mac"
        darwinFoundation.config.networking.hostName
      )
      (check "stateVersion keeps the live Darwin value" 5 darwinFoundation.config.system.stateVersion)
      (check "the primary user is declared" "fixture-user" darwinFoundation.config.system.primaryUser)
      (check "the primary user's uid is the Darwin default" 501
        darwinFoundation.config.users.users.fixture-user.uid
      )
      (check "dock defaults are managed" true
        darwinFoundation.config.system.defaults.dock.expose-group-apps
      )
      (check "touch ID sudo is enabled" true
        darwinFoundation.config.security.pam.services.sudo_local.touchIdAuth
      )
      (check "homebrew is enabled" true darwinFoundation.config.homebrew.enable)
      (check "homebrew activation refreshes metadata" true
        darwinFoundation.config.homebrew.onActivation.autoUpdate
      )
      (check "homebrew activation upgrades" true darwinFoundation.config.homebrew.onActivation.upgrade)
      (check "the shared casks are installed" true (
        lib.any (cask: cask.name == "firefox") darwinFoundation.config.homebrew.casks
      ))
      (check "the sandbox user exists on Darwin" 10001 darwinFoundation.config.users.users.pi.gid)
      (check "the Darwin sandbox group lists the primary user and the sandbox user" [
        "fixture-user"
        "pi"
      ] darwinFoundation.config.users.groups.pi.members)
      (check "the Darwin sandbox group keeps its gid" 10001 darwinFoundation.config.users.groups.pi.gid)
      (check "the personal flavor omits the disabled dupeguru cask" false (
        lib.elem "dupeguru" (caskNames darwinFoundation.config)
      ))
      (check "the personal and work casks both merge in" true (
        lib.any (cask: cask.name == "discord") darwinFoundation.config.homebrew.casks
        && lib.any (cask: cask.name == "slack") darwinFoundation.config.homebrew.casks
      ))
      (check "both flavors merge dock entries" 15 (
        builtins.length darwinFoundation.config.system.defaults.dock.persistent-apps
      ))
      (check "the personal monorepo variable is set" "/Users/fixture-user/PersonalMonorepo"
        darwinFoundation.config.environment.variables.PERSONAL_MONOREPO_LOCATION
      )
      (check "the SMB mount secret is declared" "/etc/smb_mount"
        darwinFoundation.config.age.secrets.smb-mount-config.path
      )
      (check "the Linux builder is enabled" true darwinFoundation.config.nix.linux-builder.enable)
      (check "the Linux builder cleanup job is scheduled" true (
        darwinFoundation.config.launchd.daemons ? linux-builder-gc
      ))
      (check "the colima agent is declared" true (
        darwinFoundation.config.launchd.agents ? "colima.autostartt"
      ))
      (check "the DNS daemon runs on load" true
        darwinFoundation.config.launchd.daemons.dnsmasq.serviceConfig.RunAtLoad
      )
      (check "the DNS resolver files are declared" true (
        darwinFoundation.config.environment.etc ? "resolver/big-boi-desktop.lan"
      ))
      (check "the rclone config secret lands under /Users"
        "/Users/fixture-user/.config/rclone/rclone.conf"
        darwinFoundation.config.age.secrets.rclone-config.path
      )
      (check "the Darwin sync agent runs as the primary user" "fixture-user"
        darwinFoundation.config.launchd.agents.rcloneKeepass.serviceConfig.UserName
      )
      (check "the Darwin sync agent targets the home directory" true (
        lib.elem "/Users/fixture-user/KeePass" darwinFoundation.config.launchd.agents.rcloneKeepass.serviceConfig.ProgramArguments
      ))
    ]
    ++ case "darwin-platform-opt-out" [
      (check "the platform role stays explicitly disabled" false
        darwinOptOut.config.roles.darwinUniversal.enable
      )
      (check "no primary user is declared" null darwinOptOut.config.system.primaryUser)
      (check "homebrew stays off" false darwinOptOut.config.homebrew.enable)
      (check "no homebrew upgrade is configured" false darwinOptOut.config.homebrew.onActivation.upgrade)
      (check "no homebrew metadata refresh is configured" false
        darwinOptOut.config.homebrew.onActivation.autoUpdate
      )
      (check "no dock defaults are managed" null
        darwinOptOut.config.system.defaults.dock.expose-group-apps
      )
      (check "no user agent is declared" false (darwinOptOut.config.launchd.user.agents ? fix-trackpad))
      (check "touch ID sudo stays off" false
        darwinOptOut.config.security.pam.services.sudo_local.touchIdAuth
      )
      (check "the primary user is not a known user" false (
        lib.elem "fixture-user" darwinOptOut.config.users.knownUsers
      ))
    ]
    ++ case "darwin-legacy-personal-casks" [
      (check "the legacy personal flavor omits the disabled dupeguru cask" false (
        lib.elem "dupeguru" (caskNames darwinLegacyPersonal.config)
      ))
      (check "the legacy personal flavor keeps the casks declared around it" true (
        lib.all (name: lib.elem name (caskNames darwinLegacyPersonal.config)) [
          "crystalfetch"
          "remanager"
          "utm"
        ]
      ))
    ]
    ++ (import ./migrated-foundation-optout.nix {
      inherit
        lib
        inputs
        monoLib
        root
        fixtures
        ;
    }).problems;

  cases = [
    "role-defaults"
    "disabled-roles-inert"
    "universal-base"
    "linux-universal"
    "nixos-roles"
    "copied-pi-user-role"
    "nixos-role-independence"
    "nixos-rclone"
    "shared-groups-participation"
    "home-manager-wiring"
    "darwin-foundation"
    "darwin-platform-opt-out"
    "darwin-legacy-personal-casks"
    "bootstrap-image"
  ];
}
