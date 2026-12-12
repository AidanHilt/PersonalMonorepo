# TO-BE-DELETED (husk): `git rm -r terragrunt/staging-cluster/rclone-bridge`.
#
# There is no longer a `rclone-bridge` Terraform module. The Vault side of the
# Google-Drive backup stack is four ordinary `vault-config` entries
# (`rclone-bridge`, `longhorn-backup`, `postgres-backup`, `seaweedfs-remote`),
# provisioned per environment by `nix/terraform/modules/vault`, and the KeePass
# inputs they need live in `terragrunt/staging-cluster/vault/terragrunt.hcl`.
#
# This file is comment-only on purpose: the dispatching agent had no way to
# delete a tracked file, and an empty `terragrunt.hcl` keeps the directory from
# appearing to be someone's abandoned scratch space.
