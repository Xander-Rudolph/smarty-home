{{/*
route.subdomain of every app whose route this release renders, as a sorted
JSON list. Parent chart only: subcharts can't see each other's values, but
the parent sees every enabled subchart's values merged with its defaults.
The condition is smarty.route's: the app is installed (<app>.enabled isn't
false) and route.enabled is set. The sso app is the exception: its routes
(charts/sso/templates/routes.yaml) have no route.enabled and exist whenever
the app does.
Usage: {{ include "smarty.appSubdomains" . | fromJsonArray }}
*/}}
{{- define "smarty.appSubdomains" -}}
{{- $labels := list -}}
{{- range $name, $sub := .Values -}}
{{- if and (kindIs "map" $sub) (ne $name "global") -}}
{{- $off := and (kindIs "bool" $sub.enabled) (not $sub.enabled) -}}
{{- $r := $sub.route -}}
{{- if and (not $off) (kindIs "map" $r) $r.subdomain (or $r.enabled (eq $name "sso")) -}}
{{- $labels = append $labels (lower (toString $r.subdomain)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $labels | uniq | sortAlpha | toJson -}}
{{- end }}

{{/*
Every name this release serves through Traefik, as a sorted JSON list of
FQDNs, for AdGuard's DNS rewrites (split-horizon DNS): with
global.enableTraefikRoutes the apps' routes and the LAN devices, plus
adguard.extraHostnames (and a user-set adguard.localHostnames, the old name
of that list) in any case. Each name must be a single DNS label: the
certificate is *.<domain>, which covers one level only.
Usage: {{ include "smarty.lanHostnames" . | fromJsonArray }} (parent chart)
*/}}
{{- define "smarty.lanHostnames" -}}
{{- $v := .Values -}}
{{- $labels := list -}}
{{- if $v.global.enableTraefikRoutes -}}
{{- $labels = include "smarty.appSubdomains" . | fromJsonArray -}}
{{- range include "smarty.lanDevices" . | fromJsonArray -}}
{{- $labels = append $labels .subdomain -}}
{{- end -}}
{{- end -}}
{{- $ag := $v.adguard | default dict -}}
{{- $labels = concat $labels ($ag.extraHostnames | default list) ($ag.localHostnames | default list) -}}
{{- $domain := lower (toString $v.global.domain) -}}
{{- $hosts := list -}}
{{- range $labels -}}
{{- $l := lower (toString .) -}}
{{- if not (regexMatch "^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$" $l) -}}
{{- fail (printf "LAN hostname %q (an app's route.subdomain or an adguard.extraHostnames entry) must be a single DNS label such as status: the certificate is *.%s, which covers one level only" (toString .) $domain) -}}
{{- end -}}
{{- $hosts = append $hosts (printf "%s.%s" $l $domain) -}}
{{- end -}}
{{- $hosts | uniq | sortAlpha | toJson -}}
{{- end }}
