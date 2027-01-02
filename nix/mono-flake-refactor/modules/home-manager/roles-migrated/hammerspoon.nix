{ lib, config, ... }:
import ./_role.nix {
  inherit lib config;
  role = "hammerspoon";
  settings = {
    home.file.".hammerspoon/init.lua".source = ../config-files/hammerspoon-init.lua;
  };
}
