{
  lib,
  sharedGroups,
  ...
}:
import ../tests/system.nix {
  inherit
    lib
    sharedGroups
    ;
}
