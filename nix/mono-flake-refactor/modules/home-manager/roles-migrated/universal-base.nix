{
  pkgs,
  lib,
  config,
  ...
}:
let
  vim = import ./_vim.nix;
  zsh = import ./_zsh.nix { inherit pkgs; };
in
import ./_role.nix {
  inherit lib config;
  role = "universalBase";
  defaultEnable = true;
  settings = lib.mkMerge [
    vim
    zsh
    { programs.home-manager.enable = true; }
  ];
}
