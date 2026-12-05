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
}
