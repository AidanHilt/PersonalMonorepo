{
  inputs,
  globals,
  pkgs,
  ...
}:

{
  home.file.".hammerspoon/init.lua".source = ../config-files/hammerspoon-init.lua;
}
