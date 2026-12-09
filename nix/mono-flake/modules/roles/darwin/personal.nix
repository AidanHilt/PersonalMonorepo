{
  inputs,
  globals,
  pkgs,
  machine-config,
  lib,
  ...
}:

let
  personalMonorepoLocation = "${machine-config.userBase}/${machine-config.username}/PersonalMonorepo";

  linuxBuilderClean = inputs.scripts.packages.${pkgs.system}.linux-builder-clean;
in

{
  imports = [
    ./_docker.nix
    ./_smb-mount.nix

    ./hosts.nix
    ./rclone.nix
  ];

  environment.variables = {
    PERSONAL_MONOREPO_LOCATION = "${personalMonorepoLocation}";
  };

  environment.systemPackages = with pkgs; [
    inputs.scripts.packages.${pkgs.system}.kommit
    inputs.scripts.packages.${pkgs.system}.pi-auth-port-forward

    pre-commit
    socat
    sshuttle
  ];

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
        #iTerm
        "/Applications/Ghostty.app"
        #Settings
        "/System/Applications/System Settings.app"
        #Firefox
        "/Applications/Firefox.app"
        #VSCode
        "/Applications/Visual Studio Code.app"
        #Discord
        "/Applications/Discord.app"
        #Parsec
        "/Applications/Parsec.app"
        #Spotify
        "/Applications/Spotify.app"
        #ActivityMonitor
        "/System/Applications/Utilities/Activity Monitor.app"
        #KeePassXC
        "/Applications/KeePassXC.app"
      ];
    };
  };

  nix = {
    linux-builder = {
      enable = true;
      ephemeral = false;
      supportedFeatures = [
        "kvm"
        "benchmark"
        "big-parallel"
      ];
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      # config.boot.binfmt.emulatedSystems = [ "x86_64-linux" ];
      # config = {
      #   virtualisation = {
      #     darwin-builder = {
      #       diskSize = 120 * 1024;
      #       memorySize = 12 * 1024;
      #     };
      #     cores = 8;
      #   };
      # };
    };

    settings = {
      trusted-users = [
        "aidan"
        "root"
      ];
    };
  };

  # `ephemeral = false` above means the linux-builder VM keeps its disk image
  # (/var/lib/linux-builder/nixos.qcow2) across restarts, so its Nix store
  # grows without bound. Collect the VM's garbage weekly.
  #
  # This is a SYSTEM daemon rather than a per-user agent because the builder's
  # ssh key (/etc/nix/builder_ed25519) is root-only, so `ssh linux-builder`
  # only works as root -- which is exactly the identity a system daemon runs
  # as. Weekly is deliberate: the image grows over weeks, and an in-VM full
  # garbage collection is expensive enough that more often would be churn.
  # Resetting the VM is left to a manual `sudo linux-builder-clean --reset`,
  # since it discards everything inside it.
  launchd.daemons.linux-builder-gc = {
    # A plain string (not an attrset path) so nix-darwin's `wait4path` wrapper
    # applies: the daemon must not exec anything from /nix before the store is
    # mounted.
    command = "${linuxBuilderClean}/bin/linux-builder-clean";
    serviceConfig = {
      # 0 = Sunday.
      StartCalendarInterval = [
        {
          Weekday = 0;
          Hour = 3;
          Minute = 0;
        }
      ];
      # The script package declares no runtimeInputs (ssh/launchctl/id/rm/du
      # are host binaries), and a launchd daemon inherits only a minimal
      # environment, so spell the PATH out.
      EnvironmentVariables.PATH = "${pkgs.openssh}/bin:${pkgs.coreutils}/bin:/usr/bin:/bin:/usr/sbin:/sbin";
      StandardOutPath = "/var/log/linux-builder-gc.log";
      StandardErrorPath = "/var/log/linux-builder-gc.log.error";
    };
  };
}
