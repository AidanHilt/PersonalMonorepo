# Hyperion's user-facing Darwin stack without the agenix-backed roles or the nested Linux builder.
{
  inputs,
  globals,
  pkgs,
  machine-config,
  lib,
  ...
}:

let
  monorepoConstants = import ../roles/universal/_personal-monorepo-constants.nix {
    inherit machine-config;
  };
in

{
  imports = [
    ../roles/darwin/hosts.nix
    ./utm-test-finish.nix
  ];

  environment = {
    inherit (monorepoConstants) variables;

    interactiveShellInit = inputs.scripts.interactiveShellInit;

    systemPackages = with pkgs; [
      inputs.scripts.packages.${pkgs.system}.all
      inputs.scripts.packages.${pkgs.system}.cluster-setup
      inputs.scripts.packages.${pkgs.system}.cluster-teardown
      inputs.scripts.packages.${pkgs.system}.docker-reset
      inputs.scripts.packages.${pkgs.system}.kommit
      inputs.scripts.packages.${pkgs.system}.pi-auth-port-forward

      act
      age
      agenix
      bruno-cli
      cargo
      check-jsonschema
      cocogitto
      coreutils
      detect-secrets
      dotenvx
      eza
      gettext
      go
      jq
      k9s
      kind
      kubebuilder
      kubecm
      kubeconform
      kubectl
      kubernetes-helm
      local.helmfmt
      nodejs_24
      nss
      openbao
      opentofu
      p7zip
      postgresql
      pre-commit
      python3
      rustc
      socat
      sshuttle
      syncthing
      terragrunt
      vault
      watchexec
      weechat
      yamlfmt
      yamllint
      yarn
      yq-go
    ];
  };

  nix.settings.trusted-users = [
    machine-config.username
    "root"
  ];

  home-manager.users.${machine-config.username}.programs.git.settings.safe.directory = lib.mkForce [
    "${machine-config.userBase}/${machine-config.username}/PersonalMonorepo"
  ];

  homebrew.casks = [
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

  system.defaults.dock.persistent-apps = [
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
}
