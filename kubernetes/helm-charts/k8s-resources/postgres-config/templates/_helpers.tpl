{{/*
  postgres-config.mergeRequirements
  ---------------------------------
  Merges one application's `cluster` requirements into the effective cluster config,
  failing rendering on anything that cannot be reconciled:

    - maps are merged recursively;
    - lists are unioned, deduplicated and sorted, so two applications can both require
      preload libraries or extensions without conflicting;
    - scalars have to agree. A requirement that contradicts a value already resolved
      (by the chart defaults, an environment override, or an earlier application)
      aborts rendering instead of silently picking one.

  Arguments (a dict):
    base         (dict)   effective cluster config, mutated in place
    requirement  (dict)   the application's `cluster` requirements
    app          (string) the application key, for error messages
    path         (string) dotted path of `requirement`, for error messages

  Returns the merged config as YAML; decode with `fromYaml`.
*/}}
{{- define "postgres-config.mergeRequirements" -}}
  {{- $base := .base -}}
  {{- $app := .app -}}
  {{- $path := .path -}}
  {{- range $key, $required := .requirement -}}
    {{- $keyPath := ternary $key (printf "%s.%s" $path $key) (eq $path "") -}}
    {{- $current := get $base $key -}}
    {{- if kindIs "map" $required -}}
      {{- if and $current (not (kindIs "map" $current)) -}}
        {{- fail (printf "postgres-config: %q requires %s to be a map, but the effective cluster config resolves it to %v" $app $keyPath $current) -}}
      {{- end -}}
      {{- $merged := include "postgres-config.mergeRequirements" (dict "base" (default (dict) $current) "requirement" $required "app" $app "path" $keyPath) | fromYaml -}}
      {{- $_ := set $base $key $merged -}}
    {{- else if kindIs "slice" $required -}}
      {{- if and $current (not (kindIs "slice" $current)) -}}
        {{- fail (printf "postgres-config: %q requires %s to be a list, but the effective cluster config resolves it to %v" $app $keyPath $current) -}}
      {{- end -}}
      {{- $_ := set $base $key (concat (default (list) $current) $required | uniq | sortAlpha) -}}
    {{- else if and (not (kindIs "invalid" $current)) (ne (toString $current) "") (ne (toString $current) (toString $required)) -}}
      {{- fail (printf "postgres-config: %q requires %s=%v, but the effective cluster config already resolves it to %v; make the two agree, or change the requirement" $app $keyPath $required $current) -}}
    {{- else -}}
      {{- $_ := set $base $key $required -}}
    {{- end -}}
  {{- end -}}
{{- $base | toYaml -}}
{{- end -}}

{{/*
  postgres-config.effectiveCluster
  --------------------------------
  The `cluster` block with every enabled application's requirements merged in, in
  application-key order (Go templates range maps in sorted key order, so the result is
  deterministic). An entry is a catalog entry when it declares `role`, and it is enabled by
  `common.isItemEnabled`: its own `enabled` flag, or the flag of the app named in its
  `groupName`.

  Returns the merged cluster config as YAML; decode with `fromYaml`.
*/}}
{{- define "postgres-config.effectiveCluster" -}}
  {{- $cluster := deepCopy (default (dict) .Values.cluster) -}}
  {{- range $appName, $app := .Values -}}
    {{- if ne $appName "cluster" -}}
      {{- if kindIs "map" $app -}}
        {{- if hasKey $app "role" -}}
          {{- if include "common.isItemEnabled" (dict "item" $app "Values" $.Values) -}}
            {{- with $app.cluster -}}
              {{- $cluster = include "postgres-config.mergeRequirements" (dict "base" $cluster "requirement" . "app" $appName "path" "") | fromYaml -}}
            {{- end -}}
          {{- end -}}
        {{- end -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
{{- $cluster | toYaml -}}
{{- end -}}
