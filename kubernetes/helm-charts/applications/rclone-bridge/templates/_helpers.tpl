{{/*
  The environment root inside the shared remote (values.yaml, `rcloneBridge.root`): both planes serve `<remote>:<root>` and
  the backup plane's bucket-init initContainer creates `<root>/<bucket>`, keeping each environment's buckets in their own
  directory of the ONE shared Drive remote. values.yaml carries no value for it, so an omitted, empty, traversal or
  multi-component root fails the render instead of falling back to one directory shared by every environment.
*/}}
{{- define "rclone-bridge.root" -}}
  {{- $root := .Values.rcloneBridge.root | default "" -}}
  {{- if not $root -}}
    {{- fail "rcloneBridge.root is required: it names this environment's directory in the shared remote, and the two planes plus the bucket-init initContainer serve <remote>:<root> rather than the remote's top level" -}}
  {{- end -}}
  {{- if not (regexMatch "^[A-Za-z0-9][A-Za-z0-9._-]*$" $root) -}}
    {{- fail (printf "rcloneBridge.root %q is not one safe path component: expected [A-Za-z0-9][A-Za-z0-9._-]*, so no slash, no leading dot and no traversal can leave this environment" $root) -}}
  {{- end -}}
  {{- $root -}}
{{- end -}}
