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
Fails on a user name that can't be a key of the credentials Secret, which
also keeps spaces, ":" and line breaks out of the password and ACL files.
No ".": kubectl's jsonpath {.data.<user>} reads it as a path separator.
secret.yaml and mosquitto.acl include it before they use the names.
*/}}
{{- define "mosquitto.checkUsers" -}}
{{- range .Values.auth.users }}
{{- if not (and (kindIs "string" .) (regexMatch `^[-_a-zA-Z0-9]+$` .)) }}
{{- fail (printf "mosquitto.auth.users: %q must be a string of ASCII letters, digits, \"-\" and \"_\" (it is a key of the %s Secret)" (toString .) $.Values.auth.secretName) }}
{{- end }}
{{- end }}
{{- end }}

{{/*
The broker's ACL file from auth.acl: one "user" block per entry of
auth.users. Fails on a rule that isn't "<access> <topic filter>" and on an
acl entry for a user that isn't in auth.users. A topic may not hold a line
break (YAML also breaks lines at U+0085, U+2028 and U+2029), which would add
lines to the file.
*/}}
{{- define "mosquitto.acl" -}}
{{- include "mosquitto.checkUsers" . -}}
{{- $acl := .Values.auth.acl | default dict -}}
{{- range $user, $_ := $acl -}}
{{- if not (has $user $.Values.auth.users) -}}
{{- fail (printf "mosquitto.auth.acl.%s: %q is not in mosquitto.auth.users: add it there, or drop its rules with mosquitto.auth.acl.%s: null" $user $user $user) -}}
{{- end -}}
{{- end -}}
# Managed by the smarty-home chart (mosquitto.auth.acl). A client may only
# use the topics under its user; a user without rules gets no access.
{{- range $user := .Values.auth.users }}
{{- $rules := index $acl $user | default list }}
{{- if not (kindIs "slice" $rules) }}
{{- fail (printf "mosquitto.auth.acl.%s must be a list of rules" $user) }}
{{- end }}

user {{ $user }}
{{- range $rules }}
{{- $rule := toString . }}
{{- $parts := splitn " " 2 $rule }}
{{- $topic := $parts._1 | default "" }}
{{- $levels := splitList "/" $topic }}
{{- $ok := and (kindIs "string" .) (has $parts._0 (list "read" "write" "readwrite" "deny")) (ne $topic "") (eq $topic (trim $topic)) (not (regexMatch `[\p{Cc}\x{2028}\x{2029}]` $topic)) }}
{{- range $i, $level := $levels }}
{{- if and (contains "+" $level) (ne $level "+") }}{{ $ok = false }}{{ end }}
{{- if and (contains "#" $level) (or (ne $level "#") (ne (add1 $i) (len $levels))) }}{{ $ok = false }}{{ end }}
{{- end }}
{{- if not $ok }}
{{- fail (printf "mosquitto.auth.acl.%s: rule %q must be \"<read|write|readwrite|deny> <topic filter>\", with + and # each a whole topic level and # only last. Quote rules: YAML drops an unquoted \" #\" as a comment." $user $rule) }}
{{- end }}
topic {{ $rule }}
{{- end }}
{{- end }}
{{- end }}
