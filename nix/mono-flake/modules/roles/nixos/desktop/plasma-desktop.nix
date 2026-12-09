{
  inputs,
  globals,
  pkgs,
  machine-config,
  lib,
  ...
}:

{
  services = {
    desktopManager.plasma6.enable = true;

    displayManager.sddm.enable = true;

    displayManager.sddm.wayland.enable = true;
  };

  environment.systemPackages = with pkgs; [
    # Bruno GUI for driving the API collection at
    # kubernetes/operators/operators/miura/test/api by hand; the headless
    # `bru` CLI comes from the personal-development role. nixpkgs declares
    # bruno for linux and darwin, so a desktop role is enough -- no overlay.
    bruno
    kdePackages.kcalc
    kdePackages.kcharselect
    # kdialog is what nix/agentic-ai-stack/approval-helper auto-detects for its
    # approval prompts on this desktop; without it on system PATH the helper
    # errors out and falls back to tmux.
    kdePackages.kdialog
    kdePackages.kcolorchooser
    kdePackages.kolourpaint
    kdePackages.ksystemlog
    kdePackages.sddm-kcm
    kdiff3
    kdePackages.isoimagewriter
    kdePackages.partitionmanager
    hardinfo2
    haruna
    wayland-utils
    wl-clipboard
  ];
}
