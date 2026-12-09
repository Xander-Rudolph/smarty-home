{{/*
CrowdSec's bouncer plugin in k3s's Traefik (k3s.crowdsecBouncer). Used by
k3s-traefik.yaml (Traefik's side), crowdsec-bouncer-key.yaml (the key) and
checks.yaml.
*/}}

{{/* "true" when Traefik gets the bouncer (checks.yaml refuses the
     combinations where enabled alone isn't enough). */}}
{{- define "smarty.crowdsecBouncer.on" -}}
{{- $cb := (.Values.k3s | default dict).crowdsecBouncer | default dict -}}
{{- if and $cb.enabled .Values.k3s.manageTraefik .Values.crowdsec.enabled -}}
true
{{- end -}}
{{- end }}

{{/* Secret holding the bouncer's LAPI key (data key "key"): in the release
     namespace for the LAPI, copied to kube-system for Traefik. The LAPI
     registers the bouncer under the name after BOUNCER_KEY_ (crowdsec.lapi.env
     in values.yaml). */}}
{{- define "smarty.crowdsecBouncer.secret" -}}
crowdsec-bouncer-key
{{- end }}

{{- define "smarty.crowdsecBouncer.envName" -}}
BOUNCER_KEY_traefik
{{- end }}

{{/* Where Traefik mounts that Secret. */}}
{{- define "smarty.crowdsecBouncer.keyDir" -}}
/run/secrets/crowdsec-bouncer
{{- end }}

{{/* The plugin's alias in Traefik (experimental.localPlugins and the
     Middleware's spec.plugin key must match) and its Go module. */}}
{{- define "smarty.crowdsecBouncer.plugin" -}}
crowdsec-bouncer
{{- end }}

{{- define "smarty.crowdsecBouncer.module" -}}
github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin
{{- end }}

{{/*
Plugin options (the Middleware's spec.plugin.crowdsec-bouncer). Traefik
matches option names without regard to case and ignores unknown ones without
a word, so a misspelled option is simply off: checks.yaml verifies the ones
that keep the LAN and the house reachable.
- stream: the plugin fetches new and lifted bans every updateIntervalSeconds
  and answers each request from memory, never waiting for the LAPI.
- updateMaxFailure -1: failed fetches (LAPI down, restarting, not up yet
  after a reboot, key refused) never turn into 403s for everyone; the bans
  already fetched stay in force until they expire.
- streamStartupBlock false: the first fetch doesn't hold up Traefik's start.
- metricsUpdateIntervalSeconds 0: no usage reports to the LAPI. Each new
  Traefik pod has a new address, for which the LAPI adds a bouncer entry
  (traefik@<address>) at its first request; the plugin's first report and
  first fetch went out together, the LAPI tried to add the entry twice and
  refused one of them, and when that was the fetch, a restarted Traefik had
  no bans for one more updateIntervalSeconds.
- The client address: from the pod network (cloudflared), the last
  X-Forwarded-For entry outside it, i.e. the address Cloudflare appended
  (the visitor's, whatever the visitor sent); from anywhere else, the
  connection's own address. The same entry CrowdSec's parser takes from the
  JSON access log.
- clientTrustedIPs pass without any check.
- The LAPI key comes from a file (the mounted Secret), not from this spec.
*/}}
{{- define "smarty.crowdsecBouncer.options" -}}
{{- $cb := .Values.k3s.crowdsecBouncer -}}
enabled: true
logLevel: INFO
crowdsecMode: stream
crowdsecLapiScheme: http
crowdsecLapiHost: {{ printf "%s-service.%s.svc.cluster.local:8080" .Release.Name .Release.Namespace | quote }}
crowdsecLapiKeyFile: {{ printf "%s/key" (include "smarty.crowdsecBouncer.keyDir" .) | quote }}
updateIntervalSeconds: {{ $cb.updateIntervalSeconds | int }}
updateMaxFailure: -1
streamStartupBlock: false
metricsUpdateIntervalSeconds: 0
forwardedHeadersCustomName: X-Forwarded-For
forwardedHeadersTrustedIPs:
  - {{ .Values.global.podCIDR | quote }}
clientTrustedIPs:
  {{- range $cb.clientTrustedIPs }}
  - {{ . | quote }}
  {{- end }}
{{- end }}

{{/*
The plugin's files (files/crowdsec-bouncer-plugin/src) as ConfigMap data. A
ConfigMap key can't contain "/", so pkg/ip/ip.go is stored as pkg__ip__ip.go
and mounted back at its path (smarty.crowdsecBouncer.pluginItems).
*/}}
{{- define "smarty.crowdsecBouncer.pluginDir" -}}
files/crowdsec-bouncer-plugin/src/
{{- end }}

{{- define "smarty.crowdsecBouncer.pluginData" -}}
{{- $dir := include "smarty.crowdsecBouncer.pluginDir" . -}}
{{- $data := dict -}}
{{- range $path, $content := .Files.Glob (printf "%s**" $dir) -}}
{{- $_ := set $data (trimPrefix $dir $path | replace "/" "__") (toString $content) -}}
{{- end -}}
{{- toYaml $data -}}
{{- end }}

{{- define "smarty.crowdsecBouncer.pluginItems" -}}
{{- $dir := include "smarty.crowdsecBouncer.pluginDir" . -}}
{{- range $path, $_ := .Files.Glob (printf "%s**" $dir) }}
- key: {{ trimPrefix $dir $path | replace "/" "__" }}
  path: {{ trimPrefix $dir $path }}
{{- end }}
{{- end }}

{{/* The plugin's release, from its version.go ("" if not found). */}}
{{- define "smarty.crowdsecBouncer.pluginVersion" -}}
{{- $line := .Files.Get (printf "%sversion.go" (include "smarty.crowdsecBouncer.pluginDir" .)) | regexFind "pluginVersion = \"v[0-9][^\"]*\"" -}}
{{- regexFind "v[0-9][^\"]*" $line -}}
{{- end }}

{{/* Changes with the plugin's files and options: Traefik reads both only
     when it starts, so a change has to restart it. */}}
{{- define "smarty.crowdsecBouncer.checksum" -}}
{{- printf "%s\n%s" (include "smarty.crowdsecBouncer.pluginData" .) (include "smarty.crowdsecBouncer.options" .) | sha256sum -}}
{{- end }}

{{/* "true" for an IPv4/IPv6 address or CIDR the plugin accepts (roughly
     for IPv6); the plugin refuses to start on anything else, and then
     every HTTPS route is down. */}}
{{- define "smarty.isIPOrCIDR" -}}
{{- $v := toString . -}}
{{- $octet := "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])" -}}
{{- if regexMatch (printf "^(%s\\.){3}%s(/(3[0-2]|[12]?[0-9]))?$" $octet $octet) $v -}}
true
{{- else if regexMatch "^[0-9a-fA-F:.]*:[0-9a-fA-F:.]*(/(12[0-8]|1[01][0-9]|[1-9]?[0-9]))?$" $v -}}
true
{{- end -}}
{{- end }}
