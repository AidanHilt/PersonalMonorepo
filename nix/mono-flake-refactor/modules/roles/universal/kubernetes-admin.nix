# This stores common configuration for running kubernetes. Note that this will not have shell configurations, as we like doing those in Home Manager.
# That configuration is located here:

{
  inputs,
  globals,
  pkgs,
  machine-config,
  config,
  ...
}:

{
  environment.systemPackages = with pkgs; [
    k9s
    kind
    kubecm
    kubectl
    kubernetes-helm

    age
    jq

    # cluster-setup / cluster-teardown are scripts-flake programs, so the
    # scripts input's pin must contain them: host-evaluation reads each
    # host's toplevel name, which never forces environment.systemPackages, so
    # a stale pin fails only on a real host build. Bump the pin with
    # `nix flake update scripts` after nix/scripts changes land.
    inputs.scripts.packages.${pkgs.system}.cluster-setup
    inputs.scripts.packages.${pkgs.system}.cluster-teardown

    # REASON We need to access config, which is not available in the let statement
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
    owner = "${machine-config.username}";
  };
}
