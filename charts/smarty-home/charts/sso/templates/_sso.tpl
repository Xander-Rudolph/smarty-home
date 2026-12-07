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
