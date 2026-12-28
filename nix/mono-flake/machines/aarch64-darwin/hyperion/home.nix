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
    ../../../home-manager/modules/firefox.nix
    ../../../home-manager/modules/git.nix
    ../../../home-manager/modules/hammerspoon.nix
    ../../../home-manager/modules/kubernetes.nix
    ../../../home-manager/modules/vim.nix
    ../../../home-manager/modules/vscode.nix
    ../../../home-manager/modules/zsh.nix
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
