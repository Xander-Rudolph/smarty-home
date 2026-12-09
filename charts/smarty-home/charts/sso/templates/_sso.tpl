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

{{/* Name of the chart's login theme (files/theme), as mounted in Keycloak. */}}
{{- define "sso.themeName" -}}
smarty-home
{{- end }}

{{/*
The login theme the chart gives its realms: "smarty-home" (the chart's theme)
or "" (Keycloak's stock theme). Usage: include "sso.loginTheme" .
The chart's theme extends keycloak.v2, which Keycloak 27 removed: with a
27+ image tag it is refused rather than silently not loading (Keycloak
would show its stock pages and log an error on each). Tags that don't start
with a version number (nightly, latest) aren't checked.
*/}}
{{- define "sso.loginTheme" -}}
{{- $t := .Values.keycloak.loginTheme | default "" | toString -}}
{{- if not (has $t (list "" (include "sso.themeName" .))) -}}
{{- fail (printf "sso.keycloak.loginTheme: %q is neither %q (the chart's theme) nor \"\" (Keycloak's stock theme). To use another theme, set \"\" and pick it in the admin console" $t (include "sso.themeName" .)) -}}
{{- end -}}
{{- $tag := toString .Values.keycloak.image.tag -}}
{{- if and $t (regexMatch "^v?[0-9]+[.]" $tag) (ge (regexFind "[0-9]+" $tag | atoi) 27) -}}
{{- fail (printf "sso.keycloak.loginTheme: the chart's login theme %q extends keycloak.v2 (PatternFly 5), which Keycloak 27 removed (sso.keycloak.image.tag is %q): set sso.keycloak.loginTheme \"\" or port files/theme to keycloak.v3 (PatternFly 6)" $t $tag) -}}
{{- end -}}
{{- $t -}}
{{- end }}

{{/*
The chart's theme files (files/theme/<type>/...) as ConfigMap entries, as
JSON: {"files": [{"src", "key", "path", "binary"}], "assets": "<hash>"}.
ConfigMap keys can't contain "/", so a key is the path with "/" as "__";
the volume's items put each key back at its path. Files under
<type>/resources/ go into a folder named after a hash of all the files
(theme.properties names it as @ASSETS@), so browsers fetch changed files:
Keycloak serves them with a 30-day cache under a URL that stays the same
across restarts. Usage: include "sso.themeFiles" . | fromJson
*/}}
{{- define "sso.themeFiles" -}}
{{- $root := "files/theme/" -}}
{{- $text := list "properties" "css" "ftl" "js" "svg" "txt" "json" "html" -}}
{{- $binary := list "woff2" "woff" "ttf" "otf" "png" "jpg" "jpeg" "gif" "ico" "webp" -}}
{{- $sums := list -}}
{{- range $src, $_ := .Files.Glob (printf "%s**" $root) -}}
{{- $sums = append $sums (printf "%s %s" ($.Files.Get $src | sha256sum) $src) -}}
{{- end -}}
{{- if not (.Files.Get (printf "%slogin/theme.properties" $root)) -}}
{{- fail (printf "sso: %slogin/theme.properties is missing from the chart" $root) -}}
{{- end -}}
{{- $assets := join "\n" $sums | sha256sum | trunc 10 -}}
{{- $files := list -}}
{{- $keys := dict -}}
{{- range $src, $_ := .Files.Glob (printf "%s**" $root) -}}
{{- $rel := trimPrefix $root $src -}}
{{- $key := replace "/" "__" $rel -}}
{{- if or (not (regexMatch "^[-._a-zA-Z0-9]+$" $key)) (gt (len $key) 253) -}}
{{- fail (printf "sso: theme file %s: use only letters, digits, '-', '_' and '.' in its path (it becomes ConfigMap key %q)" $src $key) -}}
{{- end -}}
{{- if hasKey $keys $key -}}
{{- fail (printf "sso: theme files %s and %s both become ConfigMap key %q" (get $keys $key) $src $key) -}}
{{- end -}}
{{- $_ := set $keys $key $src -}}
{{- $ext := regexFind "[^.]*$" $rel | lower -}}
{{- if not (or (has $ext $text) (has $ext $binary)) -}}
{{- fail (printf "sso: theme file %s: unknown file type %q (text: %s; binary: %s)" $src $ext (join ", " $text) (join ", " $binary)) -}}
{{- end -}}
{{- $path := regexReplaceAll "^([^/]+/resources)/" $rel (printf "${1}/%s/" $assets) -}}
{{- $files = append $files (dict "src" $src "key" $key "path" $path "binary" (has $ext $binary)) -}}
{{- end -}}
{{- dict "files" $files "assets" $assets | toJson -}}
{{- end }}

{{/*
The login theme the chart gives the master realm (the admin console's
sign-in): sso.loginTheme, or "" with keycloak.loginThemeMaster false.
*/}}
{{- define "sso.masterLoginTheme" -}}
{{- $m := .Values.keycloak.loginThemeMaster -}}
{{- if not (kindIs "bool" $m) -}}
{{- fail (printf "sso.keycloak.loginThemeMaster must be true or false without quotes, not %s" (ternary "empty" (printf "%s %q" (kindOf $m) (toString $m)) (kindIs "invalid" $m))) -}}
{{- end -}}
{{- if $m }}{{ include "sso.loginTheme" . }}{{ end -}}
{{- end }}

{{/*
Traefik rule part for Keycloak's admin side requested from outside the LAN:
the admin console and API (/admin) and the master realm (/realms/master, the
admin console's sign-in), from a client smarty.lanOnlyMatch refuses without
vpn. That is always the pod network, which includes everything from the
Cloudflare Tunnel, and the VPN subnets (global.vpn.subnets); with
global.lanCIDRs, everyone outside them. sso-admin-lan-only
(admin-lan-only.yaml) answers these 403; Keycloak's own rule (routes.yaml)
leaves them out.
*/}}
{{- define "sso.adminNotFromLAN" -}}
{{- $lan := include "smarty.lanOnlyMatch" (dict "ctx" . "vpn" false) | fromJson -}}
(PathPrefix(`/admin`) || PathPrefix(`/realms/master`)) && {{ $lan.deny }}
{{- end }}
