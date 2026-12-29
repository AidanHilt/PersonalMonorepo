terraform {}

include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

inputs = {
  basename(dirname(get_terragrunt_dir())) = true
  email                                   = get_env("EMAIL_ADDR")
  authentik_base_url                      = "https://iam.staging-cluster-lb.lan"
  vpn_auth                                = get_env("VPN_AUTH")
  vpn_config                              = get_env("VPN_CONFIG")
  vault_url                               = get_env("VAULT_ADDR")
  vault_token                             = get_env("VAULT_TOKEN")
  kubeconfig_context                      = "staging-cluster"
  hwr_applicationkey                      = run_cmd("--terragrunt-quiet", "keepass-retrieve-secret", "--secret-path", "Server/MyScript", "--key-name", "Username")
  hwr_hmac                                = run_cmd("--terragrunt-quiet", "keepass-retrieve-secret", "--secret-path", "Server/MyScript")
  open_subtitles_username                 = run_cmd("--terragrunt-quiet", "keepass-retrieve-secret", "--secret-path", "Internet/OpenSubtitles", "--key-name", "Username")
  open_subtitles_password                 = run_cmd("--terragrunt-quiet", "keepass-retrieve-secret", "--secret-path", "Internet/OpenSubtitles")
  miura_username                          = run_cmd("--terragrunt-quiet", "keepass-retrieve-secret", "--secret-path", "Server/Miura Dev Push Secret", "--key-name", "Username")
  miura_password                          = run_cmd("--terragrunt-quiet", "keepass-retrieve-secret", "--secret-path", "Server/Miura Dev Push Secret")
  drive_client_id                         = run_cmd("--terragrunt-quiet", "keepass-retrieve-secret", "--secret-path", "Server/Rclone Bridge", "--key-name", "Username")
  drive_client_secret                     = run_cmd("--terragrunt-quiet", "keepass-retrieve-secret", "--secret-path", "Server/Rclone Bridge")
  drive_token                             = run_cmd("--terragrunt-quiet", "keepass-retrieve-secret", "--secret-path", "Server/Rclone Bridge", "--key-name", "token")
  access_key                              = run_cmd("--terragrunt-quiet", "keepass-retrieve-secret", "--secret-path", "Server/Seaweedfs", "--key-name", "Username")
  secret_key                              = run_cmd("--terragrunt-quiet", "keepass-retrieve-secret", "--secret-path", "Server/Seaweedfs")
}
