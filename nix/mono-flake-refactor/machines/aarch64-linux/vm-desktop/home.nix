{
  inputs,
  globals,
  pkgs,
  lib,
  system,
  machine-config,
  ...
}:

{
  imports = [
    #../../../modules/home-manager/modules/atils.nix
    ../../../modules/home-manager/modules/firefox.nix
    ../../../modules/home-manager/modules/kubernetes.nix
    ../../../modules/home-manager/modules/vim.nix
    ../../../modules/home-manager/modules/vscode.nix
    ../../../modules/home-manager/modules/zsh.nix
  ];

  home.stateVersion = "24.11";

  # Let Home Manager install and manage itself.
  programs.home-manager.enable = true;
}
