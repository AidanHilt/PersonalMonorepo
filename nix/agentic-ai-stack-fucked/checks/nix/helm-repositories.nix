# lib-common.sh helm chart-repository seeding, exercised hermetically.

{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  # lib-common.sh's helm chart-repository seeding, exercised hermetically
  # against a fixture chart tree: repositories.yaml is pinned byte-for-byte.
  # Only the pure derivation runs -- not helm_seed_repositories (the part
  # that writes, as `pi`) -- and nothing touches host state or the network.
  helm-repositories =
    pkgs.runCommand "helm-repositories-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.diffutils
          pkgs.findutils
          pkgs.gawk
        ];
      }
      ''
        set -eu
        export PERSONAL_MONOREPO_LOCATION="$PWD/monorepo"
        # The whole scripts/ directory is referenced, not just the aggregator: it
        # resolves the libraries beside itself.
        . ${../../scripts}/lib-common.sh

        mkdir -p charts/a charts/b
        cat >charts/a/Chart.lock <<'EOF'
        dependencies:
        - name: common
          repository: https://bjw-s-labs.github.io/helm-charts/
          version: 1.5.1
        - name: redis
          repository: oci://registry-1.docker.io/cloudpirates
          version: 0.14.0
        - name: k8s-resources-common
          repository: file://../../lib/k8s-resources-common
          version: 0.1.0
        digest: sha256:0000000000000000000000000000000000000000000000000000000000000000
        generated: "2025-01-01T00:00:00Z"
        EOF
        cat >charts/b/Chart.lock <<'EOF'
        dependencies:
        - name: common
          repository: https://bjw-s-labs.github.io/helm-charts
          version: 1.5.1
        - name: valkey
          repository: https://valkey.io/valkey-helm/
          version: 0.9.3
        digest: sha256:0000000000000000000000000000000000000000000000000000000000000000
        generated: "2025-01-01T00:00:00Z"
        EOF

        helm_repositories_yaml "$PWD/charts" >actual.yaml
        cat >expected.yaml <<'EOF'
        apiVersion: ""
        generated: "1970-01-01T00:00:00Z"
        repositories:
        - name: bjw-s-labs-github-io-helm-charts
          url: https://bjw-s-labs.github.io/helm-charts/
        - name: valkey-io-valkey-helm
          url: https://valkey.io/valkey-helm/
        EOF
        if ! diff -u expected.yaml actual.yaml; then
          echo "helm-repositories-check FAIL: derived repositories.yaml differs from expected (see diff above)" >&2
          exit 1
        fi

        helm_repositories_yaml "$PWD/no-such-chart-tree" >empty.yaml
        cat >empty-expected.yaml <<'EOF'
        apiVersion: ""
        generated: "1970-01-01T00:00:00Z"
        repositories: []
        EOF
        if ! diff -u empty-expected.yaml empty.yaml; then
          echo "helm-repositories-check FAIL: a chart tree with no Chart.lock must derive an empty repositories document (see diff above)" >&2
          exit 1
        fi

        touch $out
      '';
}
