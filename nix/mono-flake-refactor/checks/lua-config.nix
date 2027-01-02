{ pkgs, root, ... }:
pkgs.runCommand "lua-config-check"
  {
    nativeBuildInputs = [
      pkgs.lua52Packages.luacheck
      pkgs.stylua
    ];
  }
  ''
    cd ${root}
    stylua --check modules/home-manager/config-files/*.lua
    luacheck --no-color modules/home-manager/config-files
    touch $out
  ''
