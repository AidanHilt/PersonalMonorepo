# The knative-config chart was RETIRED on 2026-12-12 — miura owns the
# KnativeServing/KnativeEventing custom resources now.
#
# See kubernetes/operators/operators/miura/IMPLEMENTERS.md, "Knative platform
# ownership", and this chart's own IMPLEMENTERS.md. The knative-operator itself
# (the `knative` app in master-stack/values.yaml) is still an environment
# prerequisite; miura is a consumer of it, never an installer.
#
# Nothing renders from this directory any more: templates/main.yaml and
# templates/namespace.yaml are comment-only stubs, so re-enabling the app entry
# would create nothing. Delete this chart directory (Chart.yaml, Chart.lock,
# README.md, IMPLEMENTERS.md, values.yaml, templates/) once the miura-owned
# instance has been verified on a recreated cluster.
