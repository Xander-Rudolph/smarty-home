{{/*
Shared helpers for the smarty-home subcharts.

Helm compiles the parent chart and every subchart into one template namespace,
so the local subcharts under charts/ include these directly. That also means the
subcharts only render as part of this umbrella chart (they already depend on its
global values and its "<release>-configmap").
*/}}

{{/* Resource name: fullnameOverride, else "<release>-<chart>". */}}
{{- define "smarty.fullname" -}}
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

{{- define "smarty.selectorLabels" -}}
app.kubernetes.io/name: {{ default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "smarty.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "smarty.selectorLabels" . }}
app.kubernetes.io/part-of: smarty-home
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Config storage for one app: a PersistentVolume plus the claim bound to it,
named <release>-<fullname>-pv / -pvc (the original subcharts' naming).
  - global.storageMode "hostPath" (or a per-app hostPath): a directory on the
    node, <global.hostPath>/<app hostPath | configPath>.
  - otherwise NFS: <global.nfs.server>:<global.configPath>/<app configPath>.
Apps that need several directories mount this one claim with subPath.
Usage: {{ include "smarty.storage" . }}
*/}}
{{- define "smarty.storage" -}}
{{- $name := printf "%s-%s" .Release.Name (include "smarty.fullname" .) -}}
{{- $dir := .Values.hostPath | default .Values.configPath | default .Chart.Name -}}
{{- $local := or .Values.hostPath (eq (.Values.global.storageMode | default "nfs") "hostPath") -}}
apiVersion: v1
kind: PersistentVolume
metadata:
  name: {{ $name }}-pv
  labels:
    {{- include "smarty.labels" . | nindent 4 }}
spec:
  accessModes:
    - ReadWriteMany
  capacity:
    storage: {{ .Values.global.configCapacity }}
  {{- if $local }}
  hostPath:
    path: {{ .Values.global.hostPath }}/{{ $dir }}
    type: DirectoryOrCreate
  {{- else }}
  nfs:
    path: {{ .Values.global.configPath }}/{{ $dir }}
    server: {{ .Values.global.nfs.server }}
  mountOptions:
    - nfsvers=4.1
  {{- end }}
  persistentVolumeReclaimPolicy: Retain
  volumeMode: Filesystem
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: {{ $name }}-pvc
  labels:
    {{- include "smarty.labels" . | nindent 4 }}
spec:
  accessModes:
    - ReadWriteMany
  resources:
    requests:
      storage: {{ .Values.global.configCapacity }}
  storageClassName: ""
  volumeMode: Filesystem
  volumeName: {{ $name }}-pv
{{- end }}

{{/* Public hostname of an app: <route.subdomain>.<global.domain> */}}
{{- define "smarty.host" -}}
{{- printf "%s.%s" .Values.route.subdomain .Values.global.domain -}}
{{- end }}

{{/* spec.entryPoints and spec.tls shared by every IngressRoute. */}}
{{- define "smarty.routeEntry" -}}
entryPoints:
  {{- toYaml .Values.global.traefik.entryPoints | nindent 2 }}
{{- if .Values.global.traefik.tls }}
tls: {}
{{- end }}
{{- end }}

{{/*
Traefik IngressRoute matching <route.subdomain>.<global.domain>.
Every route is host-based: once the Cloudflare Tunnel forwards public
hostnames to Traefik, a route without a Host() match would answer for any
hostname. With route.sso the request must first pass the oauth2-proxy /
Keycloak ForwardAuth middleware (global.sso.middleware).
Usage: {{ include "smarty.route" (dict "ctx" . "port" 8080) }}
Optional keys: "service" (defaults to the fullname); "ssoMiddlewares", names
of Middlewares in the release namespace that run after the SSO middleware and
are attached only together with it, e.g. one that signs the SSO user in to
the app.
*/}}
{{- define "smarty.route" -}}
{{- $ctx := .ctx -}}
{{- $route := $ctx.Values.route | default dict -}}
{{- $middlewares := list -}}
{{- if and $route.sso $ctx.Values.global.sso.enabled -}}
{{- $middlewares = prepend (.ssoMiddlewares | default list) $ctx.Values.global.sso.middleware -}}
{{- end -}}
{{- if and $ctx.Values.global.enableTraefikRoutes $route.enabled }}
apiVersion: {{ $ctx.Values.global.traefik.apiVersion }}
kind: IngressRoute
metadata:
  name: {{ include "smarty.fullname" $ctx }}
  labels:
    {{- include "smarty.labels" $ctx | nindent 4 }}
spec:
  {{- include "smarty.routeEntry" $ctx | nindent 2 }}
  routes:
    - match: Host(`{{ include "smarty.host" $ctx }}`)
      kind: Rule
      {{- with $middlewares }}
      middlewares:
        {{- range . }}
        - name: {{ . }}
        {{- end }}
      {{- end }}
      services:
        - name: {{ .service | default (include "smarty.fullname" $ctx) }}
          port: {{ .port }}
{{- end }}
{{- end }}

{{/*
Value of one key of an existing Secret, so generated credentials survive
upgrades; a new random alphanumeric string when the Secret or key is absent.
Usage: {{ include "smarty.secretValue" (dict "ctx" . "secret" "name" "key" "k" "length" 32) }}
*/}}
{{- define "smarty.secretValue" -}}
{{- $existing := lookup "v1" "Secret" .ctx.Release.Namespace .secret -}}
{{- if and $existing $existing.data (hasKey $existing.data .key) -}}
{{- index $existing.data .key | b64dec -}}
{{- else -}}
{{- randAlphaNum (.length | default 32) -}}
{{- end -}}
{{- end }}

{{/*
bcrypt hash of a password that is stable across upgrades: reuses the hash
stored under <key> in the existing Secret while <passwordKey> is unchanged.
Usage: {{ include "smarty.bcrypt" (dict "ctx" . "secret" "name" "key" "admin-hash" "passwordKey" "admin-password" "password" $pw) }}
*/}}
{{- define "smarty.bcrypt" -}}
{{- $existing := lookup "v1" "Secret" .ctx.Release.Namespace .secret -}}
{{- if and $existing $existing.data (hasKey $existing.data .key) (hasKey $existing.data .passwordKey) (eq (index $existing.data .passwordKey | b64dec) .password) -}}
{{- index $existing.data .key | b64dec -}}
{{- else -}}
{{- bcrypt .password -}}
{{- end -}}
{{- end }}
