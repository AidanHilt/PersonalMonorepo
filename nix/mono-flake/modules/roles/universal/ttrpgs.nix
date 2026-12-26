# Pathfinder 2e authoring tools. Both packages come from the pf2tools-nix
# flake (`nix/pf2tools-nix` in this monorepo), whose overlay flake.nix applies
# through `baseOverlays`; the overlay only carries them on aarch64-darwin and
# x86_64-linux, which are the only platforms the upstream builds support.
{ pkgs, ... }:

{
  environment.systemPackages = [
    pkgs.pf2monster
    pkgs.pf2scribe
  ];
}
