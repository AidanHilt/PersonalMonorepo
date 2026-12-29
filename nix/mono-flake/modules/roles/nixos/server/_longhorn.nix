{
  inputs,
  globals,
  pkgs,
  machine-config,
  lib,
  ...
}:

{
  environment.systemPackages = with pkgs; [
    openiscsi
    # The host half of Longhorn's RWX share-manager path: the share-manager
    # mount runs through the node's own mount binary, which needs mount.nfs
    # (this package also supplies rpcinfo/showmount). Without it the kernel
    # rejects the mount with "NFS: mount program didn't pass remote address."
    nfs-utils
  ];

  services.openiscsi = {
    enable = true;
    name = machine-config.hostname;
  };
}
