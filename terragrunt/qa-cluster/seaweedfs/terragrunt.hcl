terraform {
  # The seaweedfs provider talks to the SeaweedFS S3 API directly, and that
  # service is ClusterIP-only (the istio gateway only routes the web UI), so a
  # local port-forward has to be up for `plan` and `apply` to work. These hooks
  # own that forward: the state file at local.seaweedfs_forward_pidfile records
  # the pid of a forward this hook started, so teardown only ever kills our own.
  before_hook "seaweedfs_s3_port_forward_up" {
    commands = ["apply", "plan"]
    execute = ["/bin/sh", "-c", <<-EOT
      pf_context="$1"
      pf_pidfile="$2"
      pf_port=8333
      pf_attempts=30
      if [ -f "$pf_pidfile" ]; then
        pf_previous_pid=$(cat "$pf_pidfile" 2>/dev/null)
        if [ -z "$pf_previous_pid" ] || ! kill -0 "$pf_previous_pid" 2>/dev/null; then
          rm -f "$pf_pidfile"
        fi
      fi
      if nc -z localhost "$pf_port" 2>/dev/null; then
        echo "terragrunt: localhost:$pf_port already accepting connections, reusing the existing forward (it was not started by these hooks, so it is left running afterwards)" >&2
        exit 0
      fi
      kubectl --context "$pf_context" -n seaweedfs port-forward svc/seaweedfs-s3 "$pf_port:8333" >/dev/null 2>&1 &
      pf_forward_pid=$!
      echo "$pf_forward_pid" > "$pf_pidfile"
      echo "terragrunt: started kubectl port-forward for svc/seaweedfs-s3 on localhost:$pf_port (pid $pf_forward_pid, context $pf_context)" >&2
      pf_waited=0
      while [ "$pf_waited" -lt "$pf_attempts" ]; do
        if nc -z localhost "$pf_port" 2>/dev/null; then
          exit 0
        fi
        sleep 0.5
        pf_waited=$((pf_waited + 1))
      done
      echo "terragrunt: error: svc/seaweedfs-s3 did not become reachable on localhost:$pf_port within 15s, so the seaweedfs provider would fail" >&2
      exit 1
    EOT
    , "sh", local.environment_vars.inputs.kubeconfig_context, local.seaweedfs_forward_pidfile]
  }

  after_hook "seaweedfs_s3_port_forward_down" {
    commands = ["apply", "plan"]
    execute = ["/bin/sh", "-c", <<-EOT
      pf_pidfile="$1"
      if [ -f "$pf_pidfile" ]; then
        pf_forward_pid=$(cat "$pf_pidfile" 2>/dev/null)
        if [ -n "$pf_forward_pid" ]; then
          kill "$pf_forward_pid" 2>/dev/null || true
          echo "terragrunt: stopped the kubectl port-forward these hooks started (pid $pf_forward_pid)" >&2
        fi
        rm -f "$pf_pidfile"
      fi
      exit 0
    EOT
    , "sh", local.seaweedfs_forward_pidfile]
  }
}


include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

locals {
  environment_vars          = read_terragrunt_config(find_in_parent_folders("env.hcl"))
  seaweedfs_forward_pidfile = "/tmp/terragrunt-seaweedfs-forward-${local.environment_vars.inputs.kubeconfig_context}.pid"
}

inputs = merge(local.environment_vars.inputs, {
  access_key                              = run_cmd("--terragrunt-quiet", "keepass-retrieve-secret", "--secret-path", "Server/Seaweedfs", "--key-name", "Username")
  basename(dirname(get_terragrunt_dir())) = true
  secret_key                              = run_cmd("--terragrunt-quiet", "keepass-retrieve-secret", "--secret-path", "Server/Seaweedfs")
})
