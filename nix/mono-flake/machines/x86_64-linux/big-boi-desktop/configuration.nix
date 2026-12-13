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
    ../../../modules/roles/nixos/vscode-server.nix
    ../../../modules/roles/nixos/desktop/virtual-machine.nix

    ../../../modules/roles/universal/personal-development.nix
  ];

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

  # Route the LoadBalancer pools of the kind clusters managed from another
  # machine (cluster-setup --remote) onto the LAN, per the intent files that
  # script writes to ~/.local/state/kind-<cluster>-lb.yaml on this host.
  kubernetesAdmin.lbReconciler.enable = true;

  # The staging cluster, as a single-node RKE2 server on this host instead of
  # the kind cluster `cluster-setup` used to create here: Longhorn's V1 data
  # engine cannot run inside kind (its iSCSI frontend needs a host whose kernel
  # iSCSI support is not namespaced -- see that module's header).
  #
  # DELIBERATELY FALSE. Importing the module installs nothing; this flag is the
  # one-time install knob for the unit, the ArgoCD bootstrap manifests, the
  # staging-rke2-helper at /etc/staging-rke2-helper and the single sudo rule
  # that reaches it. Flip it to true and rebuild once to install them; the
  # cluster itself is then started and stopped with nix/scripts'
  # staging-cluster-setup / staging-cluster-teardown, never by a rebuild.
  kubernetesAdmin.stagingRke2.enable = false;

  # `pi` group/user and `aidan`'s membership in it are now provisioned by
  # modules/roles/universal/_pi-user.nix (imported via universal-base.nix),
  # not per-host.
}
