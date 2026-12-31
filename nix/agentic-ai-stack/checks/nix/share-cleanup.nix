{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  share-cleanup =
    pkgs.runCommand "share-cleanup-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.findutils
          pkgs.gawk
          pkgs.gnugrep
        ];
        harness = ../../tests/share-cleanup.test.sh;
        libCommon = ../../scripts/lib-common.sh;
        libs = ../../scripts/libs;
      }
      ''
        set -eu
        root="$PWD/stack"
        mkdir -p "$root/tests" "$root/scripts"
        awk -v bash="${pkgs.bash}/bin/bash" '
          $0 == "#!/usr/bin/env bash" { print "#!" bash; next }
          { print }
        ' "$harness" > "$root/tests/share-cleanup.test.sh"
        cp "$libCommon" "$root/scripts/lib-common.sh"
        cp -R "$libs" "$root/scripts/libs"
        bash "$root/tests/share-cleanup.test.sh"
        touch $out
      '';
}
