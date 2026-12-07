{{/*
Expand the name of the chart.
*/}}
{{- define ".helm.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define ".helm.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define ".helm.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define ".helm.labels" -}}
helm.sh/chart: {{ include ".helm.chart" . }}
{{ include ".helm.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define ".helm.selectorLabels" -}}
app.kubernetes.io/name: {{ include ".helm.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Create the name of the service account to use
*/}}
{{- define ".helm.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include ".helm.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
"true" when route.ssoLogin applies: Frigate's route exists and sits behind
the SSO middleware, so Traefik hands Frigate the SSO user's headers.
*/}}
{{- define "frigate.ssoLogin" -}}
{{- $r := .Values.route | default dict -}}
{{- if and .Values.global.enableTraefikRoutes $r.enabled $r.sso .Values.global.sso.enabled $r.ssoLogin -}}
true
{{- end -}}
{{- end }}

{{/*
The config.yml keys the chart sets, as JSON [[path, value], ...]:
auth.enabled, plus the proxy keys with ssoLogin. The first start seeds them
and files/sso-login.py applies them to the live file at every start (with
ssoLogin it also removes other proxy.header_map keys).
*/}}
{{- define "frigate.authSettings" -}}
{{- $on := eq (include "frigate.ssoLogin" .) "true" -}}
{{- $s := list (list (list "auth" "enabled") (not $on)) -}}
{{- if $on -}}
{{- $p := .Values.proxyAuth | default dict -}}
{{- /* Headers oauth2-proxy sets, Traefik replaces (the sso chart's
       authResponseHeaders) and Frigate's nginx passes to its auth check. */ -}}
{{- $headers := list "x-auth-request-preferred-username" "x-auth-request-email" "x-auth-request-user" -}}
{{- if not (has (lower ($p.userHeader | default "")) $headers) -}}
{{- fail (printf "frigate.proxyAuth.userHeader %q must be X-Auth-Request-Preferred-Username, X-Auth-Request-Email or X-Auth-Request-User" ($p.userHeader | default "")) -}}
{{- end -}}
{{- $s = append $s (list (list "proxy" "header_map" "user") $p.userHeader) -}}
{{- /* Frigate matches role names case-sensitively and falls back to viewer,
       so "Admin" would quietly not be admin. Custom roles live in
       config.yml's auth.roles; sso-login.py warns about unknown ones. */ -}}
{{- $rolePattern := "^[a-z0-9_]+$" -}}
{{- with $p.roleMap -}}
{{- if not (kindIs "map" .) -}}
{{- fail "frigate.proxyAuth.roleMap must map Frigate roles to lists of Keycloak groups" -}}
{{- end -}}
{{- range $role, $groups := . -}}
{{- if or (not (regexMatch $rolePattern $role)) (not (kindIs "slice" $groups)) (empty $groups) -}}
{{- fail (printf "frigate.proxyAuth.roleMap.%s must be a list of Keycloak groups such as [\"/household\"], under a lowercase Frigate role name (admin, viewer or one of Frigate's auth.roles; letters, digits and _)" $role) -}}
{{- end -}}
{{- end -}}
{{- $s = append $s (list (list "proxy" "header_map" "role") "X-Auth-Request-Groups") -}}
{{- $s = append $s (list (list "proxy" "header_map" "role_map") .) -}}
{{- end -}}
{{- if not (regexMatch $rolePattern (toString ($p.defaultRole | default ""))) -}}
{{- fail (printf "frigate.proxyAuth.defaultRole %q must be a lowercase Frigate role: admin, viewer or one of Frigate's auth.roles (role names are case-sensitive)" (toString ($p.defaultRole | default ""))) -}}
{{- end -}}
{{- $s = append $s (list (list "proxy" "default_role") $p.defaultRole) -}}
{{- $logout := $p.logoutUrl -}}
{{- if not $logout -}}
{{- /* The sso chart's host (its route.subdomain, auth), as in Homepage's links. */ -}}
{{- $sso := printf "https://auth.%s" .Values.global.domain -}}
{{- $realm := required "global.sso.realm is required for frigate route.ssoLogin" .Values.global.sso.realm -}}
{{- $logout = printf "%s/oauth2/sign_out?rd=%s" $sso (urlquery (printf "%s/realms/%s/protocol/openid-connect/logout" $sso $realm)) -}}
{{- end -}}
{{- $s = append $s (list (list "proxy" "logout_url") $logout) -}}
{{- end -}}
{{- toJson $s -}}
{{- end }}
