# TO-BE-DELETED (husk): `git rm nix/terraform/modules/rclone-bridge/infra.nix`
# and the now-empty `modules/rclone-bridge/` directory.
#
# This module used to own the Vault side of the Google-Drive backup stack: the
# rclone-bridge config secret (rclone.conf + the per-plane SigV4 auth-key CSVs)
# and the three consumer credential secrets. All four are now ordinary
# `vault-config` entries (`rclone-bridge`, `longhorn-backup`, `postgres-backup`,
# `seaweedfs-remote`), provisioned by the generic per-entry generator in
# `modules/vault` -- their data comes from that chart's values, and the SigV4
# secrets and the Drive OAuth material are Terraform variables sourced from
# KeePass in `terragrunt/<cluster>/vault/terragrunt.hcl`.
#
# The file is only kept as a valid, empty module because `flake.nix` builds a
# package for every `modules/*/infra.nix` it finds; the dispatching agent had no
# way to delete a tracked file.
{ lib, ... }:
{ }
