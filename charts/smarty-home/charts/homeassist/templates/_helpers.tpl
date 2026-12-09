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
"true" when the init container should trust the pod network as reverse
proxy (trustProxy), i.e. when the chart routes Traefik to Home Assistant.
*/}}
{{- define "homeassist.trustProxy" -}}
{{- if and .Values.trustProxy .Values.global.enableTraefikRoutes .Values.route.enabled -}}
true
{{- end -}}
{{- end }}

{{/*
"true" when route.ssoLogin applies: Home Assistant's route exists and sits
behind the SSO.
*/}}
{{- define "homeassist.ssoLogin" -}}
{{- $r := .Values.route -}}
{{- if and .Values.global.enableTraefikRoutes $r.enabled $r.sso .Values.global.sso.enabled $r.ssoLogin -}}
true
{{- end -}}
{{- end }}

{{/*
"true" when the chart ships its smarty_sso integration
(files/custom_components): while route.ssoLogin applies, and after it was
turned off for as long as its Secret (ssoLoginSecret, kept on uninstall)
exists. Then the integration stays loaded but off, so the browsers it signed
in get Home Assistant's login page at their next renewal instead of an error
(Home Assistant answers renewals of a login whose provider is gone with HTTP
500). helm template, without a cluster, never sees the Secret.
*/}}
{{- define "homeassist.ssoComponent" -}}
{{- if include "homeassist.ssoLogin" . -}}
true
{{- else if lookup "v1" "Secret" .Release.Namespace .Values.ssoLoginSecret -}}
true
{{- end -}}
{{- end }}
