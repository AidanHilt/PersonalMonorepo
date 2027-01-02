{ pkgs, root, ... }:
let
  script = root + "/darwin-install.sh";
in
pkgs.runCommand "darwin-install-sh-check"
  {
    nativeBuildInputs = [
      pkgs.bash
      pkgs.shellcheck
    ];
  }
  ''
    bash -n ${script}
    shellcheck --shell=bash --severity=error ${script}
    touch $out
  ''
