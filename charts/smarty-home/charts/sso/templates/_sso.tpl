{{/* oauth2-proxy's session cookie; long sessions are split into <name>_0, _1, ... */}}
{{- define "sso.cookieName" -}}
_smarty_sso
{{- end }}

{{/* Base URL of the shared Keycloak/oauth2-proxy host. */}}
{{- define "sso.url" -}}
https://{{ include "smarty.host" . }}
{{- end }}

{{/* Labels for one SSO component; pass (dict "ctx" . "component" "keycloak"). */}}
{{- define "sso.selectorLabels" -}}
{{ include "smarty.selectorLabels" .ctx }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{- define "sso.labels" -}}
{{ include "smarty.labels" .ctx }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/*
Seconds in a duration of hours, minutes and seconds ("168h", "30m", "1h30m"),
the subset of Go durations that oauth2-proxy and this parser both read.
Usage: {{ include "sso.seconds" (dict "key" "session.idleTimeout" "value" "168h") }}
*/}}
{{- define "sso.seconds" -}}
{{- $v := toString .value -}}
{{- if or (eq $v "") (not (regexMatch "^([0-9]+h)?([0-9]+m)?([0-9]+s)?$" $v)) -}}
{{- fail (printf "sso.%s: %q is not a duration like 168h, 30m or 1h30m" .key $v) -}}
{{- end -}}
{{- $unit := dict "h" 3600 "m" 60 "s" 1 -}}
{{- $total := 0 -}}
{{- range regexFindAll "[0-9]+[hms]" $v -1 -}}
{{- $total = add $total (mul (regexFind "[0-9]+" . | atoi) (index $unit (regexFind "[hms]$" .))) -}}
{{- end -}}
{{- if le $total 0 -}}
{{- fail (printf "sso.%s must be longer than 0" .key) -}}
{{- end -}}
{{- /* Keycloak stores these as 32-bit seconds. */ -}}
{{- if gt $total 2147483647 -}}
{{- fail (printf "sso.%s: %q is too long" .key $v) -}}
{{- end -}}
{{- $total -}}
{{- end }}

{{/*
session.* in seconds as JSON ({"idle":..,"max":..,"refresh":..}), after
checking that they fit together. Usage: include "sso.session" . | fromJson
*/}}
{{- define "sso.session" -}}
{{- $s := .Values.session -}}
{{- $idle := include "sso.seconds" (dict "key" "session.idleTimeout" "value" $s.idleTimeout) | atoi -}}
{{- $max := include "sso.seconds" (dict "key" "session.maxLifespan" "value" $s.maxLifespan) | atoi -}}
{{- $refresh := include "sso.seconds" (dict "key" "session.refreshInterval" "value" $s.refreshInterval) | atoi -}}
{{- if gt $idle $max -}}
{{- fail (printf "sso.session.idleTimeout (%s) is longer than sso.session.maxLifespan (%s): Keycloak ends every session at maxLifespan anyway" $s.idleTimeout $s.maxLifespan) -}}
{{- end -}}
{{- /* Keycloak's idle timer only restarts when oauth2-proxy refreshes, so a
refresh interval close to idleTimeout signs out users who are still active. */ -}}
{{- if gt (mul $refresh 2) $idle -}}
{{- fail (printf "sso.session.refreshInterval (%s) must be at most half of sso.session.idleTimeout (%s): Keycloak only sees activity when oauth2-proxy refreshes" $s.refreshInterval $s.idleTimeout) -}}
{{- end -}}
{{- dict "idle" $idle "max" $max "refresh" $refresh | toJson -}}
{{- end }}
