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

let
  clear-namespace = pkgs.writeShellScriptBin "clear-namespace" ''
    # Get the namespace to delete resources from
    NAMESPACE="$1"

    # Verify that the namespace argument was provided
    if [ -z "$NAMESPACE" ]; then
      echo "Usage: $0 <namespace>"
      exit 1
    fi

    # Verify that the namespace exists
    if ! kubectl get namespace "$NAMESPACE" > /dev/null 2>&1; then
      echo "Namespace $NAMESPACE does not exist"
      exit 1
    fi

    # Get all resource types available on the cluster
    RESOURCE_TYPES=$(kubectl api-resources --verbs=delete --namespaced=true -o name | sort)

    # Delete all resources in the namespace
    for RESOURCE_TYPE in $RESOURCE_TYPES; do
      kubectl delete --all "$RESOURCE_TYPE" --namespace="$NAMESPACE"
    done
  '';

  # `cluster-setup` and `cluster-teardown` are no longer embedded bash here:
  # both are scripts-flake programs now (nix/scripts/scripts/cluster-setup and
  # nix/scripts/scripts/cluster-teardown), installed from `inputs.scripts` in
  # environment.systemPackages below so the user-facing invocation is still
  # plain `cluster-setup` / `cluster-teardown` on PATH for every host importing
  # this module. They stayed in the scripts flake so they can use its shared
  # libs (args-and-help, printing-and-output, env-checks) and be shellchecked as
  # part of that flake's checks, instead of living as a heredoc string nothing
  # could check.
  #
  # That makes `inputs.scripts` a hard requirement: the pin has to be new enough
  # to contain both packages. `host-evaluation` in flake.nix does NOT catch a
  # stale pin (it reads each host's toplevel *name*, which never forces
  # environment.systemPackages), so a pin predating these two scripts evaluates
  # clean there and fails only on a real host build with "attribute
  # 'cluster-setup' missing" -- bump it with `nix flake update scripts` after a
  # change lands in nix/scripts.
  #
  # Only local mode moved: the staging cluster is RKE2 on big-boi-desktop now
  # (modules/roles/nixos/server/staging-rke2.nix, driven by the scripts flake's
  # staging-cluster-setup / staging-cluster-teardown), so `cluster-setup
  # --remote` -- and everything that existed only for it (apiServerAddress
  # 0.0.0.0, the apiServerCertSANs patch, the kubeconfig fetch/merge, the
  # LoadBalancer intent-file write, and the privileged kind-lb-reconciler unit
  # that consumed those files) -- is gone. kind now only serves the LOCAL
  # qa-cluster.
  #
  # kind still writes its own kubeconfig cluster/user/context entries under
  # "kind-<name>"; cluster-setup renames those to the BARE cluster name right
  # after creation, so the context everyone types -- and the one
  # terragrunt/qa-cluster's kubeconfig_context inputs name -- is "qa-cluster",
  # never "kind-qa-cluster".

  update-kubeconfig = pkgs.writeShellScriptBin "update-kubeconfig" ''
    #!/bin/bash

    set -e

    # Check if required tools are available
    for cmd in yq jq age nix; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            echo "Error: $cmd is not installed or not in PATH"
            exit 1
        fi
    done

    # Set default kubeconfig path if not set
    if [ -z "$KUBECONFIG" ]; then
        KUBECONFIG="$HOME/.kube/config"
        echo "KUBECONFIG not set, using default: $KUBECONFIG"
    fi

    if [ -z "$PERSONAL_MONOREPO_LOCATION" ]; then
        echo "Error: PERSONAL_MONOREPO_LOCATION environment variable is not set"
        exit 1
    fi

    if [ ! -f "$KUBECONFIG" ]; then
        echo "Error: Kubeconfig file does not exist: $KUBECONFIG"
        exit 1
    fi

    SECRETS_FILE="$PERSONAL_MONOREPO_LOCATION/nix/mono-flake/secrets/secrets.nix"
    if [ ! -f "$SECRETS_FILE" ]; then
        echo "Error: secrets.nix file does not exist: $SECRETS_FILE"
        exit 1
    fi

    echo "Step 1: Extracting kubeconfig and stripping current-context..."

    # Step 1: Cat kubeconfig, strip current-context, store the value
    KUBECONFIG_CONTENT=$(cat "$KUBECONFIG")

    if [ -z "$KUBECONFIG_CONTENT" ]; then
        echo "Error: Failed to process kubeconfig or result is empty"
        exit 1
    fi

    echo "Successfully processed kubeconfig"

    echo "Step 2: Extracting public keys from secrets.nix..."

    # Step 2: Extract public keys for kubeconfig.age from secrets.nix
    TEMP_RECIPIENTS=$(mktemp)

    # Convert secrets.nix to JSON and extract public keys for kubeconfig.age
    nix eval --json -f "$SECRETS_FILE" | jq -r '.["kubeconfig.age"].publicKeys[]' > "$TEMP_RECIPIENTS"

    # Check if we got any keys
    if [ ! -s "$TEMP_RECIPIENTS" ]; then
        echo "Error: No public keys found for 'kubeconfig.age' in secrets.nix"
        echo "Make sure the key exists and has publicKeys defined"
        rm -f "$TEMP_RECIPIENTS"
        exit 1
    fi

    echo "Found $(wc -l < "$TEMP_RECIPIENTS") public key(s)"

    echo "Step 3: Encrypting kubeconfig with age..."

    # Step 3: Encrypt kubeconfig using age with the recipients file
    OUTPUT_FILE="$PERSONAL_MONOREPO_LOCATION/nix/mono-flake/secrets/kubeconfig.age"

    echo "$KUBECONFIG_CONTENT" | age -e -R "$TEMP_RECIPIENTS" > "$OUTPUT_FILE"

    # Clean up temporary file
    rm -f "$TEMP_RECIPIENTS"

    # Verify the output file was created
    if [ -f "$OUTPUT_FILE" ]; then
        echo "Success! Encrypted kubeconfig saved to: $OUTPUT_FILE"
        echo "File size: $(du -h "$OUTPUT_FILE" | cut -f1)"
    else
        echo "Error: Failed to create encrypted kubeconfig file"
        exit 1
    fi

    nix-commit --no-push
    update
  '';

in

{
  environment.systemPackages = with pkgs; [
    k9s
    kind
    kubecm
    kubectl
    kubernetes-helm

    # Dependencies for update-kubeconfig
    age
    jq

    clear-namespace
    update-kubeconfig

    # cluster-setup / cluster-teardown are scripts-flake programs now
    # (nix/scripts/scripts/cluster-setup and .../cluster-teardown) instead
    # of embedded bash strings in this module, so they get that flake's
    # shared libs (args-and-help, printing-and-output, env-checks) and its
    # shfmt/shellcheck checks. Referenced through inputs.scripts' package
    # set -- the pattern modules/roles/darwin/personal.nix and
    # personal-development.nix already use for scripts-flake commands -- so
    # the user-facing invocation stays plain `cluster-setup` /
    # `cluster-teardown` on PATH.
    inputs.scripts.packages.${pkgs.system}.cluster-setup
    inputs.scripts.packages.${pkgs.system}.cluster-teardown

    # REASON We need to access config, which is not available in the let statement
    # TODO(scripts-lib): migrate to scripts.lib.mkScript (nix/scripts flake) so shared libs/#include can be used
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
