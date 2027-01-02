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
    ../../../modules/home-manager/modules/firefox.nix
    ../../../modules/home-manager/modules/git.nix
    ../../../modules/home-manager/modules/hammerspoon.nix
    ../../../modules/home-manager/modules/kubernetes.nix
    ../../../modules/home-manager/modules/vim.nix
    ../../../modules/home-manager/modules/vscode.nix
    ../../../modules/home-manager/modules/zsh.nix
  ];

  home.stateVersion = "25.05";

  programs.home-manager.enable = true;

  # The pf2monster statblock preview hands its PDF to the viewer's editor id,
  # so both sides belong on the host that authors Pathfinder material.
  programs.vscode.profiles.default.extensions = [
    pkgs.pf2monster-vscode-preview
    pkgs.vscode-marketplace."ricardofrantz".pdf-preview-next
  ];
}
