{
  dnsHosts = {
    # =================
    # Personal Machines
    # =================
    "192.168.86.40" = [ "big-boi-desktop.lan" ];
    "192.168.86.41" = [ "devbox.lan" ];

    # ===================
    # 3-node prod cluster
    # ===================
    "192.168.86.2" = [ "*.prod-cluster-node-lb.lan" ];
    "192.168.86.3" = [ "*.prod-cluster-lb.lan" ];

    "192.168.86.4" = [ "optiplex-node.lan" ];
    "192.168.86.5" = [ "gaming-pc-node.lan" ];
    "192.168.86.6" = [ "laptop-node.lan" ];

    # =========================
    # Load Balancers (wildcard)
    # =========================
    "172.18.255.200" = [ "*.qa-cluster-lb.lan" ];
    "192.168.86.201" = [
      "staging-cluster-lb.lan"
      "*.staging-cluster-lb.lan"
    ];
    # The staging cluster's dedicated miura function gateway (master-stack's
    # `miura-gateway` dependentApp) gets its own load-balancer address, and so
    # its own zone -- the same second-LB-IP-with-its-own-zone shape the prod
    # cluster uses above (.2 = node LB, .3 = cluster LB). Both records are
    # needed, and neither is optional: a wildcard matches exactly one label, so
    # `*.staging-cluster-lb.lan` does not answer for `api.staging-cluster-lb.lan`
    # itself, and the function hosts (`<name>.api.staging-cluster-lb.lan`, the
    # shape miura's `--default-domain` produces) sit one label below it. The
    # address itself is pinned in the cluster's own values file
    # (kubernetes/argocd/configuration-data/staging-cluster/miura-gateway.yaml),
    # so it cannot drift from these names.
    "192.168.86.202" = [
      "api.staging-cluster-lb.lan"
      "*.api.staging-cluster-lb.lan"
    ];
  };
}
