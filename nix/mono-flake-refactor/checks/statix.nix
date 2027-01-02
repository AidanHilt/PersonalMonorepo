{ pkgs, root, ... }:
# statix over the whole mono-flake Nix source tree, not just the files a given
# change happens to touch.
pkgs.runCommand "statix-check"
  {
    nativeBuildInputs = [ pkgs.statix ];
  }
  ''
    cd ${root}
    statix check .
    touch $out
  ''
