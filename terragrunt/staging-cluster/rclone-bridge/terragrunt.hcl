terraform {}

include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

locals {
  environment_vars = read_terragrunt_config(find_in_parent_folders("env.hcl"))
}

# The Google Drive OAuth material the bridge's rclone.conf is rendered from. All
# three come from one KeePass entry (see the chart README's "Prerequisites" for
# how the token is minted with a one-off `rclone config` on a workstation).
inputs = merge(local.environment_vars.inputs, {
  basename(dirname(get_terragrunt_dir())) = true
  drive_client_id                         = run_cmd("--terragrunt-quiet", "keepass-retrieve-secret", "--secret-path", "Server/Rclone Bridge", "--key-name", "Username")
  drive_client_secret                     = run_cmd("--terragrunt-quiet", "keepass-retrieve-secret", "--secret-path", "Server/Rclone Bridge")
  drive_token                             = run_cmd("--terragrunt-quiet", "keepass-retrieve-secret", "--secret-path", "Server/Rclone Bridge", "--key-name", "token")
})
