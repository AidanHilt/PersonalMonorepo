{ libFunctions, lib, ... }:

let
  standalone = false;

  vaultProvider = import ../../lib/vault-provider.nix {
    inherit lib;
    inherit standalone;
  };
  kubernetesProvider = import ../../lib/kubernetes-provider.nix { inherit lib; };

  # vault-config is the source of truth for which services get a seaweedfs
  # stack: any entry that is enabled in that environment (its own `enabled`, or
  # the `groupName` rule in mkStacksForEnv below) and has
  # seaweedfsSecret.enabled: true gets a bucket + IAM user + vault secret
  # (currently tandoor). Nothing here hardcodes a service list.
  #
  # Ownership split: the vault module owns every Vault resource for the
  # `seaweedfs` vault-config entry -- its KV-v2 mount, policy, Kubernetes auth
  # role, and the secret holding the SeaweedFS admin access_key/secret_key.
  # This module owns only the SeaweedFS side (buckets, IAM users/policies) plus
  # the per-stack credential writes into that vault-owned mount.
  vaultConfigValues = libFunctions.loadMergedValues "vault-config";
  environments = lib.filterAttrs (envName: _: envName != "original") vaultConfigValues;

  mkStacksForEnv =
    envName: envValues:
    let
      # Mirrors the enablement rule in ../../lib/vault-secret-generator.nix's
      # mkVaultSecrets: an entry counts as enabled when its own `enabled` flag
      # is true, or when the entry it names in `groupName` is enabled in the
      # same environment. Only enabled entries get a bucket + IAM user, so the
      # seaweedfs side follows the same per-environment switches the vault side
      # does. Keep the two rules in sync.
      enabledEntries = lib.attrNames (
        lib.filterAttrs (_: value: (value.enabled or false) == true) envValues
      );
      isEnabled =
        value: (value.enabled or false) == true || builtins.elem (value.groupName or null) enabledEntries;
      seaweedfsBackedEntries = lib.filterAttrs (
        _: value: (value.seaweedfsSecret.enabled or false) == true && isEnabled value
      ) envValues;
    in
    builtins.attrValues (
      builtins.mapAttrs (
        key: value:
        libFunctions.mkSeaweedFsStack key envName {
          namespaces = value.namespaces or [ ];
          serviceAccounts = value.serviceAccounts or [ ];
          mount = value.mount or null;
        }
      ) seaweedfsBackedEntries
    );

  stacks = lib.flatten (builtins.attrValues (builtins.mapAttrs mkStacksForEnv environments));

  static = {
    variable = {
      # The admin credentials the provider below authenticates as. They are
      # supplied by each cluster's seaweedfs terragrunt inputs (from KeePass);
      # the same pair is stored in Vault by the vault module's `seaweedfs`
      # entry, which this module does not read back.
      access_key = {
        type = "string";
        description = "The pre-existing access key for seaweedfs with admin privileges";
      };

      secret_key = {
        type = "string";
        description = "The pre-existing secret key for seaweedfs with admin privileges";
        sensitive = true;
      };

      seaweedfs_endpoint = {
        type = "string";
        description = "The endpoint for the seaweedfs S3 API";
        default = "http://localhost:8333";
      };
    };

    # JonasKop/seaweedfs is published only on the Terraform registry, not
    # registry.opentofu.org, so the hostname is spelled out explicitly; tofu
    # init warns about the explicitly named registry (accepted trade-off).
    terraform.required_providers.seaweedfs = {
      source = "registry.terraform.io/JonasKop/seaweedfs";
      version = "0.2.0";
    };

    provider.seaweedfs = {
      endpoint = "\${var.seaweedfs_endpoint}";
      insecure = true;
      access_key = "\${var.access_key}";
      secret_key = "\${var.secret_key}";
    };
  };
in

lib.mkMerge (
  [
    vaultProvider
    kubernetesProvider
    static
  ]
  ++ stacks
)
