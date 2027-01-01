locals {
  nix_module_name = basename(get_terragrunt_dir())
}

# nix/terraform reads helm values and the funcrepo layout from the repository
# tree it lives in, so the build needs no input override. Its stdout becomes
# the generated config, so the build stays quiet.
generate "terranix" {
  path              = "generated-config.tf.json"
  disable_signature = true
  if_exists         = "overwrite"
  contents          = run_cmd("--terragrunt-quiet", "sh", "-c", "nix build ../../../nix/terraform/#packages.aarch64-linux.${local.nix_module_name} && cat result && rm result")
}
