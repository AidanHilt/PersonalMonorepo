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

  # Route the LoadBalancer pools of the kind clusters managed from another
  # machine (cluster-setup --remote) onto the LAN, per the intent files that
  # script writes to ~/.local/state/kind-<cluster>-lb.yaml on this host.
  kubernetesAdmin.lbReconciler.enable = true;

  # `pi` group/user and `aidan`'s membership in it are now provisioned by
  # modules/roles/universal/_pi-user.nix (imported via universal-base.nix),
  # not per-host.
}
