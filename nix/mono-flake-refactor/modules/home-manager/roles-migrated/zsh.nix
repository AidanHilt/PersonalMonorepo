{
  pkgs,
  lib,
  config,
  ...
}:
import ./_role.nix {
  inherit lib config;
  role = "zsh";
  settings = import ./_zsh.nix { inherit pkgs; };
}
