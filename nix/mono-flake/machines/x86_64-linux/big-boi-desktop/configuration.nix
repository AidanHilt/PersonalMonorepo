# Edit this configuration file to define what should be installed on
# your system.  Help is available in the configuration.nix(5) man page
# and in the NixOS manual (accessible by running ‘nixos-help’).

{
  config,
  pkgs,
  lib,
  machine-config,
  inputs,
  globals,
  ...
}:

{
  imports = [
    ./disko.nix
    ./hardware-configuration.nix

    ../../../modules/shared-machine-configs/linux-desktop.nix

    ../../../modules/roles/nixos/fixed-ip-machine.nix
    ../../../modules/roles/nixos/nvidia.nix
    ../../../modules/roles/nixos/server/staging-rke2.nix
    ../../../modules/roles/nixos/server/llama-server.nix
    ../../../modules/roles/nixos/vscode-server.nix
    ../../../modules/roles/nixos/desktop/virtual-machine.nix

    ../../../modules/roles/universal/personal-development.nix
    ../../../modules/roles/universal/ttrpgs.nix
  ];

  services.llama-server.enable = true;

  boot.loader.grub = {
    enable = true;
    efiSupport = true;
    efiInstallAsRemovable = true;
    useOSProber = true;
  };

  boot.binfmt.emulatedSystems = [ "aarch64-linux" ];

  # This host goes black with a visible cursor after being idle: the NVIDIA
  # open driver fails to restore VRAM on resume/DPMS wake unless runtime
  # power management is enabled. nvidia.nix (shared with gaming-pc-node)
  # sets powerManagement.enable = false at normal priority, so override it
  # here for this host only via lib.mkForce.
  hardware.nvidia.powerManagement.enable = lib.mkForce true;

  #boot.kernelPackages = pkgs.cachyosKernels.linuxPackages-cachyos-latest;

  # The staging cluster, as a single-node RKE2 server on this host instead of
  # the kind cluster `cluster-setup` used to create here: Longhorn's V1 data
  # engine cannot run inside kind (its iSCSI frontend needs a host whose kernel
  # iSCSI support is not namespaced -- see that module's header).
  #
  # DELIBERATELY FALSE. Importing the module installs nothing; this flag is an
  # install-and-update knob for the unit, the ArgoCD bootstrap manifests, the
  # staging-rke2-helper at /etc/staging-rke2-helper and the single sudo rule
  # that reaches it. Flip it to true and rebuild to install or update them;
  # the cluster is then started and stopped with nix/scripts'
  # staging-cluster-setup / staging-cluster-teardown, never by a rebuild.
  #
  # It NEVER starts at boot, even once enabled: this is a shared desktop and
  # gaming machine, so the module forces rke2-server out of multi-user.target's
  # boot set. A rebuild or a reboot always leaves the cluster down until
  # staging-cluster-setup runs again; plain stop/reboot keeps the data
  # directories, and only staging-cluster-teardown deletes them.
  kubernetesAdmin.stagingRke2.enable = true;

  # `pi` group/user and `aidan`'s membership in it are now provisioned by
  # modules/roles/universal/_pi-user.nix (imported via universal-base.nix),
  # not per-host.
}
