{
  pkgs,
  tag,
  goPackage,
}:
let
  # The image carries the compiled binary and nothing else: the audit reads the
  # API with the pod's service account, so it needs no cluster tooling, and it
  # writes only to the two host-path mounts.
  binary = pkgs.runCommand "pvc-restore-audit-binary" { } ''
    mkdir -p $out/bin
    cp ${goPackage}/bin/pvc-restore-audit $out/bin/pvc-restore-audit
    chmod 0555 $out/bin/pvc-restore-audit
  '';
in
{
  name = "pvc-restore-audit";
  inherit tag;

  copyToRoot = pkgs.buildEnv {
    name = "image-root";
    paths = [
      pkgs.fakeNss
      binary
    ];
  };

  config = {
    Entrypoint = [ "/bin/pvc-restore-audit" ];
    Cmd = [ "serve" ];
    # The audit runs unprivileged. Both mounted directories must be writable by
    # this id (see the chart's fsGroup), which is the only thing it needs.
    User = "20001:20001";
    WorkingDir = "/";
  };
}
