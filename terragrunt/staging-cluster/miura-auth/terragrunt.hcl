terraform {}

include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

inputs = {
  vault_url                               = get_env("VAULT_ADDR")
  vault_token                             = get_env("VAULT_TOKEN")
  kubeconfig_context                      = "staging-cluster"
  authentik_access_url                    = "https://iam.staging-cluster-lb.lan"
  authentik_token                         = run_cmd("--terragrunt-quiet", "sh", "-c", "kubectl --context staging-cluster -n authentik get secret authentik-config-secret -o jsonpath={.data.AUTHENTIK_BOOTSTRAP_TOKEN} | base64 -d")
  basename(dirname(get_terragrunt_dir())) = true
}
