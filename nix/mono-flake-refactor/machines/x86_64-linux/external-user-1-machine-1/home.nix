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
    # ../../../modules/home-manager/shared-configs/desktop-terminal.nix
    ../../../modules/home-manager/shared-configs/server.nix
  ];

  home.stateVersion = "24.11";

  # Let Home Manager install and manage itself.
  programs.home-manager.enable = true;
}
