{
  inputs,
  globals,
  pkgs,
  machine-config,
  lib,
  ...
}:

{
  imports = [
    ../../../modules/roles/darwin/darwin-universal.nix
    ../../../modules/test-configs/utm-macos-test.nix

    ../../../modules/roles/universal/ttrpgs.nix
  ];
}
