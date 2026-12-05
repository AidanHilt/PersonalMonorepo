{
  inputs,
  globals,
  pkgs,
  ...
}:

{
  # Hammerspoon itself is installed as a Homebrew cask by
  # modules/roles/darwin/darwin-universal.nix; this module only drops in the
  # config that the cask reads (accelerated arrow-key repeat -- see the
  # comments and the TUNING table in the Lua file).
  #
  # NOTE: Hammerspoon 1.x is deprecated upstream and Hammerspoon 2 is not
  # stable yet, so this pins nothing and just tracks whatever cask version is
  # current -- revisit both files when v2 ships.
  home.file.".hammerspoon/init.lua".source = ../config-files/hammerspoon-init.lua;
}
