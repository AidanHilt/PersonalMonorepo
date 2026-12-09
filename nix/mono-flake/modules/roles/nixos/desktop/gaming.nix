{
  inputs,
  globals,
  pkgs,
  machine-config,
  lib,
  ...
}:

{
  imports = [ ];

  # TODO Parsec works, but it's kind of ugly. See if we can add a pretty application too
  environment.systemPackages = lib.mkIf (pkgs.system == "x86_64-linux") (
    with pkgs;
    [
      discord
      sunshine
      # TODO This was causing build failures, due to issues with tests in openLDAP. Not sure if we even need this, but that might need to be resolved
      lutris
      gogdl
      heroic
      usbutils
      linuxKernel.packages.linux_zen.xone
      pavucontrol
      motrix
      # itch
    ]
  );

  hardware.xone.enable = true;
  hardware.bluetooth.enable = true;

  powerManagement.cpuFreqGovernor = "schedutil";

  boot.kernelModules = [ "xone" ];

  services = {
    power-profiles-daemon.enable = false;

    pipewire = {
      enable = true;
      alsa.enable = true;
      pulse.enable = true;

      # Drop AAC (and every other A2DP codec) so Bluetooth headsets land on
      # SBC-XQ instead. AAC causes constant audio delay on at least one
      # headset here; a live switch to a2dp-sink-sbc_xq fixed it.
      # Upstream: https://gitlab.freedesktop.org/pipewire/pipewire/-/work_items/5253
      # and https://github.com/NixOS/nixpkgs/issues/528030.
      # Note the list order does NOT set a default codec -- only removing the
      # unwanted codecs is a lever. Widen this list if a device that needs
      # aptX/LDAC/AAC shows up.
      wireplumber.extraConfig."51-bt-disable-aac" = {
        "monitor.bluez.properties" = {
          bluez5.codecs = [ "sbc_xq" ];
        };
      };
    };

    sunshine = {
      enable = true;
      autoStart = true;
      capSysAdmin = true;
      openFirewall = true;
    };
  };

  programs.gamemode.enable = true;

  # Make sure your user is in the audio group
  users.users.${machine-config.username}.extraGroups = [ "audio" ];

  programs.steam = lib.mkIf (pkgs.system == "x86_64-linux") {
    enable = true;
  };
}
