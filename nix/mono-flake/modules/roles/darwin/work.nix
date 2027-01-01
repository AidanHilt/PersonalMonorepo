{
  inputs,
  globals,
  pkgs,
  machine-config,
  lib,
  ...
}:

{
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
        #iTerm
        "/Applications/iTerm.app"
        #Settings
        "/System/Applications/System Settings.app"
        #Firefox
        "/Applications/Firefox.app"
        #VSCode
        "/Applications/Visual Studio Code.app"
        #Slack
        "/Applications/Slack.app"
        #Keeper
        "/Applications/Keeper Password Manager.app"
      ];
    };
  };
}
