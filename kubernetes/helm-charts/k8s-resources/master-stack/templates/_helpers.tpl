{{/*
  The single sync retry policy for every generated Application, included by
  all four branches (main.yaml top-level and dependentApps, multihost.yaml
  top-level and dependentApps). It is hardcoded rather than taken from
  values because every unexcluded top-level values key renders as an
  Application.

  Usage: {{- include "master-stack.syncRetry" $ | nindent 4 }}
*/}}
{{- define "master-stack.syncRetry" -}}
retry:
  limit: 20
  refresh: true
  backoff:
    duration: 5s
    factor: 2
    maxDuration: 5m
{{- end -}}

{{- define "common.generateEnabledValues" -}}
  {{- $passThroughKeys := .passThroughKeys -}}
  {{- $values := .Values | toJson | fromJson -}}
  {{- range $key, $value := $values }}
    {{- if has $key $passThroughKeys }}
{{ $key }}:
{{ toYaml $value | indent 2 }}
    {{- else if and (kindIs "map" $value) (hasKey $value "destinationNamespace") }}
      {{- $enabled := get $value "enabled" | default false -}}
      {{- $groupEnabled := false -}}
      {{- if hasKey $value "groupName" -}}
        {{- $groupName := get $value "groupName" -}}
        {{- $group := get ($values | toJson | fromJson) $groupName -}}
        {{- if $group -}}
          {{- if get $group "enabled" -}}
            {{- $groupEnabled = true -}}
          {{- else -}}
            {{- $groupApp := get $group $key -}}
            {{- if or (not $groupApp) (not (hasKey $groupApp "enabled")) (get $groupApp "enabled") -}}
              {{- $groupEnabled = true -}}
            {{- end -}}
          {{- end -}}
        {{- end -}}
      {{- end -}}
      {{- if or $enabled $groupEnabled }}
{{ $key }}:
  enabled: {{ or $enabled $groupEnabled }}
      {{- end }}
    {{- end }}
  {{- end }}
{{- end }}

{{/*
  Check if an app is enabled.
  Returns true if:
    1. app.groupName is not set AND app.enabled is true
    2. app.groupName is set AND (app.enabled OR .Values.<groupName>.enabled) is true
  Otherwise returns false.

  Usage: {{- if include "common.isAppEnabled" (dict "app" $app "Values" $.Values) }}
*/}}
{{- define "common.isAppEnabled" -}}
  {{- $app := .app -}}
  {{- $values := .Values | toJson | fromJson -}}
  {{- if hasKey $app "groupName" -}}
    {{- $group := get $values $app.groupName -}}
    {{- if or (get $app "enabled") (and $group (get $group "enabled")) -}}
    {{- true -}}
    {{- end -}}
  {{- else -}}
    {{- if get $app "enabled" -}}
    {{- true -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
