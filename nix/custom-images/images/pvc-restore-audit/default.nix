{
  pkgs,
  tag,
  goPackage,
}:
let
  # The image carries the compiled binary and the fakeNss identity files, and
  # nothing else: the audit reads the API with the pod's service account, so it
  # needs no cluster tooling, and it writes only to the two host-path mounts.
  #
  # The root is assembled here rather than by `buildEnv`, which symlinks its
  # top-level entries into the store: that left `/etc` -- and the `passwd` and
  # `group` below it -- as absolute symlinks out of the rootfs, and containerd
  # refuses to start an image whose `openat("etc/passwd")` escapes it. `cp -L`
  # dereferences the fakeNss files into regular ones, so every path here is a
  # real directory or file. The uid/gid are set numerically by the Deployment,
  # which needs no entry in `passwd`.
  rootfs = pkgs.runCommand "pvc-restore-audit-rootfs" { } ''
    mkdir -p $out/etc $out/bin
    cp -rL ${pkgs.fakeNss}/etc/. $out/etc/
    cp ${goPackage}/bin/pvc-restore-audit $out/bin/pvc-restore-audit
    chmod 0555 $out/bin/pvc-restore-audit

    # The shape the runtime needs, asserted at build time. `find` is the real
    # check: one absolute symlink anywhere is enough to fail the openat.
    test -d $out/etc
    test -f $out/etc/passwd
    test -f $out/etc/group
    test -x $out/bin/pvc-restore-audit
    if [ -n "$(find $out -type l)" ]; then
      echo "image root: symlinks escape the rootfs:" >&2
      find $out -type l >&2
      exit 1
    fi
  '';
in
{
  name = "pvc-restore-audit";
  inherit tag;

  copyToRoot = rootfs;

  config = {
    Entrypoint = [ "/bin/pvc-restore-audit" ];
    Cmd = [ "serve" ];
    WorkingDir = "/";
  };
}
