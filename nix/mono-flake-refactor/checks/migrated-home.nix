{
  pkgs,
  lib,
  darwinInput,
  homeManager,
  sharedGroups,
  ...
}:
let
  report = import ../tests/migrated-home.nix {
    inherit
      lib
      pkgs
      homeManager
      sharedGroups
      ;
    darwin = darwinInput;
  };

  bash = "${pkgs.bash}/bin/bash";
in
if report.problems != [ ] then
  throw "migrated-home-check failed:\n  ${lib.concatStringsSep "\n  " report.problems}"
else
  pkgs.runCommand "migrated-home-check" { } ''
    mkdir -p $out

    cat > $out/cases.json <<'JSON'
    ${builtins.toJSON report.cases}
    JSON

    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.bash
      ]
    }:$PATH

    cat > run.sh <<'RUN'
    run() {
      if [[ -v DRY_RUN ]]; then echo "$@"; else "$@"; fi
    }
    RUN

    cat >> run.sh <<'ACTIVATION'
    ${report.updateConfigScript}
    ACTIVATION

    printf '%s' ${lib.escapeShellArg report.updateConfigContent} > expected.env

    seed=$PWD/seed
    mkdir -p "$seed"
    HOME=$seed ${bash} run.sh
    cmp expected.env "$seed/.atils/update-config.env"
    [[ $(stat -c %a "$seed/.atils/update-config.env") == 644 ]]

    edited=$PWD/edited
    mkdir -p "$edited/.atils"
    printf 'hand edited\n' > "$edited/.atils/update-config.env"
    HOME=$edited ${bash} run.sh
    printf 'hand edited\n' | cmp - "$edited/.atils/update-config.env"

    dry=$PWD/dry
    mkdir -p "$dry"
    DRY_RUN=1 HOME=$dry ${bash} run.sh > /dev/null
    [[ ! -e "$dry/.atils/update-config.env" ]]

    touch $out/activation-ok
  ''
