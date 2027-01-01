{
  config,
  lib,
  inputs,
  pkgs,
  ...
}:
let
  role = "darwinUniversal";
  roleConfig = config.roles.${role};
  inherit (roleConfig) identity;
  inherit (identity) username;

  guidedSetup = import ./_guided-setup.nix { inherit inputs pkgs; };
  piUserDarwin = import ./_pi-user-darwin.nix { inherit username; };
in
{
  imports = [
    (import ../../shared-groups/participant.nix {
      inherit role;
      groups = [ "identity" ];
      defaultEnable = true;
    })
  ];

  config = lib.mkIf roleConfig.enable (
    lib.mkMerge [
      {
        environment = {
          systemPackages = [ pkgs.defaultbrowser ];

          systemPath = [ "/opt/homebrew/bin" ];
        };

        system = {
          stateVersion = 5;

          primaryUser = username;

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
              location = "${identity.userBase}/${username}/Desktop/screenshots";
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
          knownUsers = [ username ];
          users.${username}.uid = 501;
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

        homebrew = {
          enable = true;

          onActivation = {
            autoUpdate = true;
            cleanup = "none";
            upgrade = true;
          };

          casks = [
            "bruno"
            "firefox"
            "google-chrome"
            "flux-app"
            "rectangle"
            "flycut"
            "ghostty"
            "visual-studio-code"
            "hammerspoon"
          ];
        };
      }

      guidedSetup
      piUserDarwin
    ]
  );
}
