{
  config,
  lib,
  pkgs,
  ...
}:
let
  role = "darwinWork";
in
{
  imports = [
    (import ../../shared-groups/participant.nix {
      inherit role;
      groups = [ ];
    })
  ];

  config = lib.mkIf config.roles.${role}.enable {
    environment.systemPackages = with pkgs; [
      awscli2
      google-cloud-sdk
      helm-docs
    ];

    homebrew = {
      casks = [
        "slack"
        "insomnia"
        "keeper-password-manager"
        "microsoft-remote-desktop"
        "openvpn-connect"
        "microsoft-teams"
        "microsoft-outlook"
      ];
    };

    system.defaults = {
      dock = {
        persistent-apps = [
          "/Applications/iTerm.app"
          "/System/Applications/System Settings.app"
          "/Applications/Firefox.app"
          "/Applications/Visual Studio Code.app"
          "/Applications/Slack.app"
          "/Applications/Keeper Password Manager.app"
        ];
      };
    };
  };
}
