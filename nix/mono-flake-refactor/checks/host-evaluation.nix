{
  pkgs,
  lib,
  hostReport,
  ...
}:
pkgs.runCommand "host-evaluation" { } ''
  mkdir -p $out
  echo ${lib.escapeShellArg hostReport} > $out/hosts.json
''
