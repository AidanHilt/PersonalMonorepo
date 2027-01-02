{
  lib,
  pkgs,
  darwin,
  homeManager,
  sharedGroups,
}:
let
  rolesDir = ../modules/home-manager/roles-migrated;
  modulesDir = ../modules/home-manager/modules;

  roleModules = map (name: rolesDir + "/${name}.nix") [
    "firefox"
    "git"
    "hammerspoon"
    "keepassxc"
    "kubernetes"
    "universal-base"
    "update-config"
    "vim"
    "vscode"
    "zsh"
  ];

  originalModules = map (name: modulesDir + "/${name}.nix") [
    "firefox"
    "git"
    "hammerspoon"
    "keepassxc"
    "kubernetes"
    "vim"
    "vscode"
    "zsh"
  ];

  # A migrated host enables vim and zsh through universalBase, not beside it.
  hostRoles = {
    firefox = true;
    git = true;
    hammerspoon = true;
    keepassxc = true;
    kubernetes = true;
    universalBase = true;
    updateConfig = true;
    vim = false;
    vscode = true;
    zsh = false;
  };

  # The fixture's own nixpkgs instance borrows the flake's nur and VS Code
  # package sets, which the roles reference through pkgs.
  overlays = [
    (_final: _prev: { inherit (pkgs) nur vscode-marketplace; })
  ];

  sorted = list: lib.sort (a: b: a < b) list;

  names = list: sorted (map (p: p.name) list);

  check =
    name: expected: actual:
    lib.optional (
      expected != actual
    ) "${name}: want ${builtins.toJSON expected}, got ${builtins.toJSON actual}";

  case =
    name: checks:
    let
      flat = lib.concatLists checks;
    in
    if (builtins.tryEval (builtins.deepSeq flat true)).success then
      flat
    else
      [ "${name}: evaluation failed" ];

  host =
    {
      homeDirectory,
      roles ? hostRoles,
      workMachine ? false,
    }:
    { config, ... }:
    {
      imports = [
        sharedGroups.system
        (sharedGroups.systemParticipant {
          role = "universalBase";
          groups = [ "identity" ];
          defaultEnable = true;
        })
      ];

      home-manager = {
        useGlobalPkgs = true;

        extraSpecialArgs = {
          sharedGroups.values = config.machine;
          machine-config = {
            hostname = "fixture-host";
            username = "tester";
            inherit homeDirectory;
          };
        };

        sharedModules = [ sharedGroups.homeManager ] ++ roleModules;

        users.tester = {
          home = {
            username = "tester";
            inherit homeDirectory;
            stateVersion = "26.05";
          };

          roles = lib.mapAttrs (_name: enable: { inherit enable; }) roles;
        };
      };

      users.users.tester.home = homeDirectory;

      machine.identity = {
        username = "tester";
        inherit workMachine;
      };

      system.stateVersion = "26.05";
    };

  nixos =
    {
      machineDir ? "x86_64-linux/fixture-host",
      modules,
    }:
    lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        homeManager.nixosModules.home-manager
        {
          nixpkgs.overlays = overlays;
          _module.args.machineDir = machineDir;
        }
      ]
      ++ modules;
    };

  home = config: config.home-manager.users.tester;

  enabled = nixos {
    modules = [ (host { homeDirectory = "/home/tester"; }) ];
  };

  work = nixos {
    modules = [
      (host {
        homeDirectory = "/home/tester";
        workMachine = true;
      })
    ];
  };

  disabled = nixos {
    modules = [
      (host {
        homeDirectory = "/home/tester";
        roles = lib.mapAttrs (_name: _enable: false) hostRoles;
      })
    ];
  };

  standalone = nixos {
    modules = [
      (host {
        homeDirectory = "/home/tester";
        roles = {
          universalBase = false;
          vim = true;
          zsh = true;
        };
      })
    ];
  };

  originals = lib.nixosSystem {
    system = "x86_64-linux";
    modules = [
      homeManager.nixosModules.home-manager
      {
        nixpkgs.overlays = overlays;

        home-manager = {
          useGlobalPkgs = true;

          extraSpecialArgs = {
            inputs = { };
            globals = { };
            machine-config = {
              hostname = "fixture-host";
              username = "tester";
              userBase = "/home";
            };
          };

          users.tester = {
            imports = originalModules;

            home = {
              username = "tester";
              homeDirectory = "/home/tester";
              stateVersion = "26.05";
            };
          };
        };

        users.users.tester.home = "/home/tester";
        system.stateVersion = "26.05";
      }
    ];
  };

  darwinHost = darwin.lib.darwinSystem {
    system = "aarch64-darwin";
    modules = [
      homeManager.darwinModules.home-manager
      {
        nixpkgs.overlays = overlays;
        _module.args.machineDir = "aarch64-darwin/fixture-mac";
      }
      (host { homeDirectory = "/Users/tester"; })
    ];
  };

  enabledUser = home enabled.config;
  workUser = home work.config;
  disabledUser = home disabled.config;
  standaloneUser = home standalone.config;
  originalUser = home originals.config;
  darwinUser = home darwinHost.config;

  vimParity = user: {
    inherit (user.programs.vim)
      enable
      defaultEditor
      extraConfig
      settings
      ;
  };

  zshParity = user: {
    inherit (user.programs.zsh) enable enableCompletion shellAliases;
    inherit (user.programs.zsh.history) size;
    autosuggestion = user.programs.zsh.autosuggestion.enable;
    syntaxHighlighting = user.programs.zsh.syntaxHighlighting.enable;
    ohMyZsh = user.programs.zsh.oh-my-zsh.enable;
    ohMyZshPlugins = sorted user.programs.zsh.oh-my-zsh.plugins;
    plugins = map (plugin: { inherit (plugin) name file; }) user.programs.zsh.plugins;
  };

  gitParity = user: user.programs.git.settings;

  keepassxcParity = user: {
    inherit (user.programs.keepassxc) enable;
    browserEnabled = user.programs.keepassxc.settings.Browser.Enabled;
    target = user.home.file."org.keepassxc.keepassxc_browser.json".target;
  };

  hammerspoonParity = user: baseNameOf (toString user.home.file.".hammerspoon/init.lua".source);

  vscodeParity = user: {
    inherit (user.programs.vscode) enable mutableExtensionsDir;
    userSettings = user.programs.vscode.profiles.default.userSettings;
    extensions = names user.programs.vscode.profiles.default.extensions;
  };

  firefoxParity = user: {
    inherit (user.programs.firefox) enable;
    inherit (user.programs.firefox.profiles.aidan) isDefault extraConfig;
    extensions = names user.programs.firefox.profiles.aidan.extensions.packages;
  };

  firefoxExtensions = user: user.programs.firefox.profiles.aidan.extensions.packages;

  hasAddon = addon: user: lib.any (p: lib.hasInfix addon p.name) (firefoxExtensions user);

  updateConfigScript = enabledUser.home.activation.updateConfigEnv.data;

  updateConfigContent = ''
    UPDATE__FLAKE_LOCATION="/home/tester/PersonalMonorepo/nix/mono-flake"
    UPDATE__MACHINE_NAME="fixture-host"
  '';
in
{
  problems =
    case "role-behavior" [
      (check "universalBase enables vim" true enabledUser.programs.vim.enable)
      (check "universalBase enables zsh" true enabledUser.programs.zsh.enable)
      (check "universalBase leaves stateVersion to the host" "26.05" enabledUser.home.stateVersion)
      (check "universalBase leaves the username to the host" "tester" enabledUser.home.username)
      (check "universalBase leaves the home directory to the host" "/home/tester"
        enabledUser.home.homeDirectory
      )
      (check "universalBase enables Home Manager" true enabledUser.programs.home-manager.enable)
      (check "the git role keeps the default identity" "aidanhilt2@gmail.com"
        enabledUser.programs.git.settings.user.email
      )
      (check "the keepassxc role enables the program" true enabledUser.programs.keepassxc.enable)
      (check "the hammerspoon role manages its init file" true (
        enabledUser.home.file ? ".hammerspoon/init.lua"
      ))
      (check "the vscode role disables the mutable extension directory" false
        enabledUser.programs.vscode.mutableExtensionsDir
      )
      (check "the kubernetes role adds its aliases to the shell" "kubecm switch"
        enabledUser.programs.zsh.shellAliases.kctx
      )
      (check "the kubernetes role adds its zsh plugin" true (
        lib.elem "kubectl" enabledUser.programs.zsh.oh-my-zsh.plugins
      ))
    ]
    ++ case "firefox-personal" [
      (check "firefox is enabled" true enabledUser.programs.firefox.enable)
      (check "the personal branch keeps seven shared add-ons plus three" 10 (
        builtins.length (firefoxExtensions enabledUser)
      ))
      (check "the personal branch keeps the personal add-ons" true (
        lib.all (addon: hasAddon addon enabledUser) [
          "facebook-container"
          "keepassxc-browser"
          "sponsorblock"
        ]
      ))
      (check "the personal branch has no work add-on" false (
        hasAddon "keeper-password-manager" enabledUser
      ))
      (check "the NixOS branch keeps the packaged firefox" true (
        enabledUser.programs.firefox.package != null
      ))
    ]
    ++ case "firefox-work" [
      (check "the work branch keeps seven shared add-ons plus one" 8 (
        builtins.length (firefoxExtensions workUser)
      ))
      (check "the work branch reads workMachine from the identity group" true (
        hasAddon "keeper-password-manager" workUser
      ))
      (check "the work branch drops the personal add-ons" false (
        lib.any (addon: hasAddon addon workUser) [
          "facebook-container"
          "keepassxc-browser"
          "sponsorblock"
        ]
      ))
    ]
    ++ case "shared-group-wiring" [
      (check "the work host sets workMachine through the shared group" true
        work.config.machine.identity.workMachine
      )
      (check "a Home Manager role reads back the merged identity group" work.config.machine.identity
        workUser.roles.firefox.identity
      )
      (check "the identity hostname default reaches the role" "fixture-host"
        enabledUser.roles.firefox.identity.hostname
      )
    ]
    ++ case "update-config" [
      (check "the activation block exists" true (enabledUser.home.activation ? updateConfigEnv))
      (check "the file is not a home.file entry" false (
        enabledUser.home.file ? ".atils/update-config.env"
      ))
      (check "the activation seeds the environment file" true (
        lib.hasInfix "$HOME/.atils/update-config.env" updateConfigScript
      ))
      (check "the activation only seeds an absent file" true (
        lib.hasInfix "[[ ! -e \"$target\" ]]" updateConfigScript
      ))
    ]
    ++ case "disabled" [
      (check "a disabled universalBase leaves vim off" false disabledUser.programs.vim.enable)
      (check "a disabled universalBase leaves zsh off" false disabledUser.programs.zsh.enable)
      (check "a disabled firefox role leaves firefox off" false disabledUser.programs.firefox.enable)
      (check "a disabled git role leaves git off" false disabledUser.programs.git.enable)
      (check "a disabled keepassxc role leaves keepassxc off" false
        disabledUser.programs.keepassxc.enable
      )
      (check "a disabled vscode role leaves vscode off" false disabledUser.programs.vscode.enable)
      (check "a disabled hammerspoon role manages no file" false (
        disabledUser.home.file ? ".hammerspoon/init.lua"
      ))
      (check "a disabled keepassxc role manages no native messaging file" false (
        disabledUser.home.file ? "org.keepassxc.keepassxc_browser.json"
      ))
      (check "a disabled role leaves no activation block" false (
        disabledUser.home.activation ? updateConfigEnv
      ))
      (check "a disabled firefox role leaves no activation block" false (
        disabledUser.home.activation ? firefoxProfile
      ))
    ]
    ++ case "standalone-roles" [
      (check "the vim role works without universalBase" true standaloneUser.programs.vim.enable)
      (check "the zsh role works without universalBase" true standaloneUser.programs.zsh.enable)
      (check "the vim role does not enable firefox" false standaloneUser.programs.firefox.enable)
      (check "the vim role does not seed the update config" false (
        standaloneUser.home.activation ? updateConfigEnv
      ))
    ]
    ++ case "darwin" [
      (check "option checking stays enabled" true darwinHost._module.check)
      (check "option checking stays enabled on NixOS" true enabled._module.check)
      (check "Darwin keeps the system firefox package" null darwinUser.programs.firefox.package)
      (check "Darwin rewrites the firefox profiles file" true (
        lib.hasInfix "profiles.hm" darwinUser.home.activation.firefoxProfile.data
      ))
      (check "Darwin rewrites the firefox profiles file after the link generation" true (
        lib.elem "linkGeneration" darwinUser.home.activation.firefoxProfile.after
      ))
      (check "the identity userBase default is the Darwin one" "/Users"
        darwinUser.roles.firefox.identity.userBase
      )
      (check "the identity hostname is the Darwin machine directory name" "fixture-mac"
        darwinUser.roles.firefox.identity.hostname
      )
      (check "the Darwin host keeps the personal add-ons" 10 (
        builtins.length (firefoxExtensions darwinUser)
      ))
      (check "the Darwin host seeds the update config" true (
        darwinUser.home.activation ? updateConfigEnv
      ))
    ]
    ++ case "parity" [
      (check "vim parity" (vimParity originalUser) (vimParity enabledUser))
      (check "zsh parity" (zshParity originalUser) (zshParity enabledUser))
      (check "git parity" (gitParity originalUser) (gitParity enabledUser))
      (check "keepassxc parity" (keepassxcParity originalUser) (keepassxcParity enabledUser))
      (check "hammerspoon parity" (hammerspoonParity originalUser) (hammerspoonParity enabledUser))
      (check "vscode parity" (vscodeParity originalUser) (vscodeParity enabledUser))
      (check "firefox parity" (firefoxParity originalUser) (firefoxParity enabledUser))
    ];
  cases = [
    "role-behavior"
    "firefox-personal"
    "firefox-work"
    "shared-group-wiring"
    "update-config"
    "disabled"
    "standalone-roles"
    "darwin"
    "parity"
  ];
  inherit updateConfigContent updateConfigScript;
}
