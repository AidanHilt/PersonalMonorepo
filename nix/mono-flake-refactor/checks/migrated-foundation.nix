{
  lib,
  pkgs,
  inputs,
  homeManager,
  darwinInput,
  sharedGroups,
  root,
  monoLib,
  ...
}:
import ../tests/migrated-foundation.nix {
  inherit
    lib
    pkgs
    inputs
    homeManager
    sharedGroups
    root
    monoLib
    ;
  darwin = darwinInput;
}
