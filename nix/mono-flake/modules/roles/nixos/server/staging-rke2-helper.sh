# Root half of the staging cluster's lifecycle, installed at /etc/<name> by
# modules/roles/nixos/server/staging-rke2.nix and reachable only through the
# single passwordless sudo rule that module writes for this exact path.
#
# The callers are nix/scripts' staging-cluster-setup and
# staging-cluster-teardown, which reach it over SSH as
# `sudo /etc/staging-rke2-helper <subcommand>`. Keeping every root operation
# here -- instead of granting sudo rules for systemctl and rm -- is the point:
# the sudo policy names one reviewed script, and that script validates its own
# subcommands.
#
# No shebang on purpose: staging-rke2.nix reads this file and wraps it with
# pkgs.writeShellScript, which prepends one (and runs `bash -n` over it at
# build time).
set -euo pipefail

readonly RKE2_DATA_DIR="/var/lib/rancher/rke2"
readonly LONGHORN_DATA_DIR="/var/lib/longhorn"
readonly RKE2_SERVICE="rke2-server.service"
readonly MANIFESTS_SERVICE="staging-rke2-bootstrap-manifests.service"
readonly KUBECONFIG_PATH="/etc/rancher/rke2/rke2.yaml"
# The same module puts pkgs.rke2 into environment.systemPackages, which is what
# guarantees this path; spelling it out keeps the kubectl subcommand working
# even when the PATH of an SSH session is not what a login shell would have.
readonly RKE2_BIN="/run/current-system/sw/bin/rke2"

usage() {
  cat <<'EOF'
usage: staging-rke2-helper <subcommand> [args...]

The single root entry point for the staging cluster on this host. Run it as
root (sudo); the host has exactly one sudo rule for it, a passwordless one
naming this script's path.

subcommands:
  start      Write the RKE2 bootstrap manifests, then enable and start the
             single-node server and the iSCSI socket Longhorn's V1 engine
             attaches its volume frontends through.
  stop       Stop and disable the server and stop the iSCSI socket, leaving
             the data directory intact so `start` resumes the cluster.
  teardown   Stop the server, then delete /var/lib/rancher/rke2 and
             /var/lib/longhorn. The staging cluster is ephemeral: this
             destroys every Longhorn volume and every PVC's data on it.
  kubectl    Run `rke2 kubectl` against this node's admin kubeconfig, e.g.
             `kubectl get nodes`. staging-cluster-setup waits for the node to
             report Ready through this.
EOF
}

require_root() {
  if [[ "$(id -u)" -ne 0 ]]; then
    echo "error: staging-rke2-helper must run as root, e.g. sudo /etc/staging-rke2-helper $1" >&2
    exit 1
  fi
}

ensure_bootstrap_manifests() {
  # The unit is a RemainAfterExit oneshot, so after its first run systemd
  # considers it done and will NOT run it again for a later `start` -- even
  # though teardown deleted the manifests it wrote. Stopping it first clears
  # that state. Stopping a unit that is not running is not an error.
  systemctl stop "$MANIFESTS_SERVICE" 2>/dev/null || true
  systemctl start "$MANIFESTS_SERVICE"
}

start_cluster() {
  # iSCSI first: Longhorn's V1 engine brings each volume's frontend up over an
  # iSCSI session, so iscsid has to be answering before the first volume is
  # attached. The socket is what activates the daemon.
  systemctl start iscsid.socket
  ensure_bootstrap_manifests
  # enable, not just start: services.rke2 wires the unit into multi-user.target,
  # and `stop` disables it, so this is what re-arms the next boot.
  systemctl enable --now "$RKE2_SERVICE"
  echo "==> $RKE2_SERVICE is starting; the API server answers on port 6443 once etcd and the control plane are up (usually under a minute)"
}

stop_cluster() {
  # stop before disable: a disable-only failure must not leave the server
  # running.
  systemctl stop "$RKE2_SERVICE"
  systemctl disable "$RKE2_SERVICE" 2>/dev/null || true
  # Nothing will dial the iSCSI socket once the cluster is down, and leaving
  # the daemon up would only keep stale sessions around.
  systemctl stop iscsid.socket iscsid.service 2>/dev/null || true
  echo "==> $RKE2_SERVICE stopped and disabled, iSCSI socket stopped"
}

teardown_cluster() {
  # Teardown implies stop, so this subcommand is safe on its own; the caller
  # also runs `stop` first (a no-op by then) so the output shows the order.
  stop_cluster
  # Drop the oneshot's RemainAfterExit state as well, so the next `start`
  # re-creates the manifests rather than believing it already did.
  systemctl stop "$MANIFESTS_SERVICE" 2>/dev/null || true
  echo "==> deleting $RKE2_DATA_DIR (etcd data, the admin kubeconfig and the applied manifests)"
  rm -rf -- "$RKE2_DATA_DIR"
  echo "==> deleting $LONGHORN_DATA_DIR (every Longhorn replica and volume on this host)"
  rm -rf -- "$LONGHORN_DATA_DIR"
  # A failed unit that was never reset stays in the failed state across the
  # wipe, which makes the next start look broken.
  systemctl reset-failed "$RKE2_SERVICE" 2>/dev/null || true
  echo "==> teardown complete; the next 'start' bootstraps a brand-new cluster"
}

case "${1:-}" in
-h | --help | help)
  usage
  exit 0
  ;;
esac

if [[ "$#" -eq 0 ]]; then
  echo "error: no subcommand given" >&2
  usage >&2
  exit 2
fi

subcommand="$1"
shift

require_root "$subcommand"

case "$subcommand" in
start)
  start_cluster
  ;;
stop)
  stop_cluster
  ;;
teardown)
  teardown_cluster
  ;;
kubectl)
  exec "$RKE2_BIN" kubectl --kubeconfig "$KUBECONFIG_PATH" "$@"
  ;;
*)
  echo "error: unknown subcommand: $subcommand" >&2
  usage >&2
  exit 2
  ;;
esac
