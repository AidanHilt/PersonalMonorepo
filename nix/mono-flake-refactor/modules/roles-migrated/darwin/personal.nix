{
  config,
  lib,
  inputs,
  pkgs,
  ...
}:
let
  role = "darwinPersonal";
  roleConfig = config.roles.${role};
  inherit (roleConfig) identity;

  monorepoConstants = import ../universal/_personal-monorepo-constants.nix {
    inherit (identity) userBase username;
  };

  inherit (monorepoConstants.variables) PERSONAL_MONOREPO_LOCATION;

  linuxBuilderClean = inputs.scripts.packages.${pkgs.system}.linux-builder-clean;

  docker = import ./_docker.nix { inherit pkgs; };
  smbMount = import ./_smb-mount.nix;
in
{
  imports = [
    (import ../../shared-groups/participant.nix {
      inherit role;
      groups = [ "identity" ];
    })
  ];

  config = lib.mkIf roleConfig.enable (
    lib.mkMerge [
      {
        environment = {
          variables = {
            inherit PERSONAL_MONOREPO_LOCATION;
          };

          systemPackages = with pkgs; [
            inputs.scripts.packages.${pkgs.system}.kommit
            inputs.scripts.packages.${pkgs.system}.pi-auth-port-forward

            pre-commit
            socat
            sshuttle
          ];
        };

        homebrew = {
          casks = [
            "discord"
            "steam"
            "vlc"
            "parsec"
            "keepassxc"
            "spotify"
            "tor-browser"
            "postman"
            "prismlauncher"
            "crystalfetch"
            "dupeguru"
            "remanager"
            "the-unarchiver"
            "ollama-app"
            "utm"
          ];
        };

        system.defaults = {
          dock = {
            persistent-apps = [
              "/Applications/Ghostty.app"
              "/System/Applications/System Settings.app"
              "/Applications/Firefox.app"
              "/Applications/Visual Studio Code.app"
              "/Applications/Discord.app"
              "/Applications/Parsec.app"
              "/Applications/Spotify.app"
              "/System/Applications/Utilities/Activity Monitor.app"
              "/Applications/KeePassXC.app"
            ];
          };
        };

        nix = {
          linux-builder = {
            enable = true;
            ephemeral = false;
            config.boot.binfmt.emulatedSystems = [ "x86_64-linux" ];
            supportedFeatures = [
              "kvm"
              "benchmark"
              "big-parallel"
            ];
            systems = [
              "x86_64-linux"
              "aarch64-linux"
            ];
          };

          settings = {
            trusted-users = [
              identity.username
              "root"
            ];
          };
        };

        launchd.daemons.linux-builder-gc = {
          command = "${linuxBuilderClean}/bin/linux-builder-clean";
          serviceConfig = {
            StartCalendarInterval = [
              {
                Weekday = 0;
                Hour = 3;
                Minute = 0;
              }
            ];
            EnvironmentVariables.PATH = "${pkgs.openssh}/bin:${pkgs.coreutils}/bin:/usr/bin:/bin:/usr/sbin:/sbin";
            StandardOutPath = "/var/log/linux-builder-gc.log";
            StandardErrorPath = "/var/log/linux-builder-gc.log.error";
          };
        };
      }

      docker
      smbMount
    ]
  );
}
