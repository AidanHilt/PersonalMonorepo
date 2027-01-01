{ lib, config, ... }:
import ./_role.nix {
  inherit lib config;
  role = "kubernetes";
  settings = {
    programs.zsh = {
      enable = true;

      shellAliases = {
        kctx = "kubecm switch";
        kns = "kubecm namespace";
        kctx-add = "kubecm add";
      };

      oh-my-zsh = {
        enable = true;
        plugins = [ "kubectl" ];
      };
    };
  };
}
