{ lib, config, ... }:
import ./_role.nix {
  inherit lib config;
  role = "vim";
  settings = import ./_vim.nix;
}
