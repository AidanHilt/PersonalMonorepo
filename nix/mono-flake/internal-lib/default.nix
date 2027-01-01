{
  nixpkgs,
  darwin,
  inputs,
}:

let
  inherit (nixpkgs) lib;

  # Every regular .nix file beside this one is a part, named after its
  # basename. Only the names are read here, so a part is imported on first
  # access to it.
  parts = lib.filterAttrs (
    name: type: type == "regular" && name != "default.nix" && lib.hasSuffix ".nix" name
  ) (builtins.readDir ./.);

  monoLib = builtins.listToAttrs (
    lib.mapAttrsToList (
      file: _:
      lib.nameValuePair (lib.removeSuffix ".nix" file) (
        import (./. + "/${file}") {
          inherit
            nixpkgs
            darwin
            inputs
            monoLib
            ;
        }
      )
    ) parts
  );
in
monoLib
