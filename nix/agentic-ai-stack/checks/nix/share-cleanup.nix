# The lib-common.sh macOS live-share ACL traversal, wired from the standalone
# harness in tests/.

{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  # tests/share-cleanup.test.sh derives the repository root from its own
  # location, so the build lays the harness, the source-side aggregator and the
  # include libraries out in the same relative tree they occupy in the
  # repository. The harness writes its stub binaries with
  # `#!/usr/bin/env bash`, which a sandboxed Linux build has no /usr/bin/env
  # for, so the copy's shebangs are repointed at this build's bash on the way
  # in; the harness itself is invoked through `bash` either way.
  # Nothing reaches host state: the harness replaces sudo, chmod, find and uname.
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
        root="$PWD/nix/agentic-ai-stack"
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
