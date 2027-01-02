{
  config,
  lib,
  inputs,
  pkgs,
  ...
}:
let
  role = "kubernetesAdmin";
  roleConfig = config.roles.${role};
  inherit (roleConfig.identity) username;
in
{
  imports = [
    (import ../../shared-groups/participant.nix {
      inherit role;
      groups = [ "identity" ];
    })
  ];

  config = lib.mkIf roleConfig.enable {
    environment.systemPackages = with pkgs; [
      k9s
      kind
      kubecm
      kubectl
      kubernetes-helm

      age
      jq

      inputs.scripts.packages.${pkgs.system}.cluster-setup
      inputs.scripts.packages.${pkgs.system}.cluster-teardown

      (pkgs.writeShellScriptBin "sync-kubeconfig" ''
        KUBECONFIG=''${KUBECONFIG:-$HOME/.kube/config}
        if [[ ! -d $(dirname $KUBECONFIG) ]]; then
          mkdir $(dirname $KUBECONFIG)
        fi
        cp ${config.age.secrets.kubeconfig.path} $KUBECONFIG
        chmod 600 $KUBECONFIG
      '')
    ];

    age.secrets.kubeconfig = {
      file = ../../../secrets/kubeconfig.age;
      mode = "400";
      owner = username;
    };
  };
}
