{
  lib,
  darwinInput,
  homeManager,
  sharedGroups,
  ...
}:
import ../tests/integration.nix {
  inherit
    lib
    homeManager
    sharedGroups
    ;
  darwin = darwinInput;
}
