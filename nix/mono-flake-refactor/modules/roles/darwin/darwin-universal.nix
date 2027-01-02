{
  inputs,
  globals,
  pkgs,
  machine-config,
  lib,
  ...
}:

{
  imports = [
    #./_docker.nix
    ./_guided-setup.nix
    ./_pi-user-darwin.nix

    ../universal/universal-base.nix
  ];

  environment.systemPackages = with pkgs; [
    defaultbrowser
  ];

  system = {
    stateVersion = 5;

    primaryUser = "${machine-config.username}";

    defaults = {
      dock = {
        expose-group-apps = true;
        show-recents = false;
      };

      finder = {
        AppleShowAllExtensions = true;
        AppleShowAllFiles = true;
        FXEnableExtensionChangeWarning = false;
        ShowPathbar = true;
        ShowStatusBar = true;
        FXPreferredViewStyle = "icnv";
      };

      NSGlobalDomain = {
        "com.apple.swipescrolldirection" = false;
      };

      screencapture = {
        location = "/Users/${machine-config.username}/Desktop/screenshots";
        show-thumbnail = false;
      };

      trackpad = {
        Clicking = true;
        TrackpadRightClick = true;
      };
    };
  };

  programs.zsh.enable = true;

  security.pam.services.sudo_local.touchIdAuth = true;

  users = {
    knownUsers = [ "${machine-config.username}" ];
    users."${machine-config.username}".uid = 501;
  };

  launchd.user.agents.fix-trackpad = {
    serviceConfig = {
      ProgramArguments = [
        "${pkgs.bash}/bin/bash"
        "-c"
        ''
          /usr/bin/defaults write com.apple.AppleMultitouchTrackpad TrackpadThreeFingerDrag -bool true
          /usr/bin/defaults write com.apple.driver.AppleBluetoothMultitouch.trackpad TrackpadThreeFingerDrag -bool true

          # Set for external/Bluetooth trackpad
          /usr/bin/defaults write com.apple.AppleMultitouchTrackpad Dragging -bool false
          /usr/bin/defaults write com.apple.driver.AppleBluetoothMultitouch.trackpad Dragging -bool false

          # Sometimes it's in accessibility settings
          /usr/bin/defaults write com.apple.AppleMultitouchTrackpad DragLock -bool false
          /usr/bin/defaults write com.apple.driver.AppleBluetoothMultitouch.trackpad DragLock -bool false
          /usr/bin/killall Dock
        ''
      ];
      RunAtLoad = true;
      StandardErrorPath = "/tmp/trackpad-fix.err";
      StandardOutPath = "/tmp/trackpad-fix.out";
    };
  };

  environment.systemPath = [
    "/opt/homebrew/bin"
  ];

  homebrew = {
    enable = true;

    onActivation = {
      autoUpdate = true;
      cleanup = "none";
      upgrade = true;
    };

    casks = [
      # Bruno GUI for the API collection at
      # kubernetes/operators/operators/miura/test/api; the headless `bru` CLI
      # is installed by the personal-development role.
      "bruno"
      "firefox"
      "google-chrome"
      "flux-app"
      "rectangle"
      "flycut"
      "ghostty"
      "visual-studio-code"
      # Accelerated arrow-key repeat, configured by
      # modules/home-manager/modules/hammerspoon.nix. Hammerspoon 1.x is deprecated
      # upstream and v2 is not stable yet -- take the current cask until it is.
      "hammerspoon"
    ];
  };
}
