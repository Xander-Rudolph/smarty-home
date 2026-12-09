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
With global.sidebar.enabled and route.embed, the global.sidebar.middleware
Middleware (homepage chart) runs last: it lets only Homepage frame the app.
It replaces the response's Content-Security-Policy, so path prefixes where
the app sends its own (route.ownCspPaths) get a rule of their own without it
(the longer rule wins in Traefik).
With SSO, a route whose subdomain is in global.sso.signOut.clearStorage also
gets smarty.forgetPath (see there), answered by oauth2-proxy, or with
"forgetToApp" true by the app itself, behind the same Middlewares as the
app (the SSO check and "ssoMiddlewares").
*/}}
{{- define "smarty.route" -}}
{{- $ctx := .ctx -}}
{{- $route := $ctx.Values.route | default dict -}}
{{- $sidebar := $ctx.Values.global.sidebar | default dict -}}
{{- $middlewares := list -}}
{{- if and $route.sso $ctx.Values.global.sso.enabled -}}
{{- $middlewares = prepend (.ssoMiddlewares | default list) $ctx.Values.global.sso.middleware -}}
{{- end -}}
{{- $host := include "smarty.host" $ctx -}}
{{- $rules := list -}}
{{- if and $sidebar.enabled $route.embed -}}
{{- range $route.ownCspPaths -}}
{{- $rules = append $rules (dict "match" (printf "Host(`%s`) && PathPrefix(`%s`)" $host .) "middlewares" $middlewares) -}}
{{- end -}}
{{- $rules = append $rules (dict "match" (printf "Host(`%s`)" $host) "middlewares" (append $middlewares $sidebar.middleware)) -}}
{{- else -}}
{{- $rules = list (dict "match" (printf "Host(`%s`)" $host) "middlewares" $middlewares) -}}
{{- end -}}
{{- $signOut := $ctx.Values.global.sso.signOut | default dict -}}
{{- if and $route.sso $ctx.Values.global.sso.enabled (has $route.subdomain ($signOut.clearStorage | default list)) -}}
{{- $forget := dict
  "match" (printf "Host(`%s`) && Path(`%s`) && Method(`POST`)" $host (include "smarty.forgetPath" $ctx))
  "middlewares" (append $middlewares (include "smarty.forgetMiddleware" $ctx)) -}}
{{- if not .forgetToApp -}}
{{- $_ := set $forget "middlewares" (list $ctx.Values.global.sso.middleware (include "smarty.forgetMiddleware" $ctx)) -}}
{{- $_ := set $forget "service" "oauth2-proxy" -}}
{{- $_ := set $forget "port" 4180 -}}
{{- end -}}
{{- $rules = append $rules $forget -}}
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
    {{- range $rules }}
    - match: {{ .match }}
      kind: Rule
      {{- with .middlewares }}
      middlewares:
        {{- range . }}
        - name: {{ . }}
        {{- end }}
      {{- end }}
      services:
        - name: {{ .service | default $.service | default (include "smarty.fullname" $ctx) }}
          port: {{ .port | default $.port }}
    {{- end }}
{{- end }}
{{- end }}

{{/*
Signing out of the SSO (global.sso.signOut): the address Homepage's Sign
out opens in the browser's top window, after the apps forgot their logins
(smarty.forgetPath; links of their own use smarty.signOutPageUrl).
  1. https://auth.<domain>/oauth2/sign_out (oauth2-proxy) ends the Keycloak
     session from the server (OAUTH2_PROXY_BACKEND_LOGOUT_URL, with the ID
     token its cookie holds) and clears its cookie, then sends the browser to
  2. Keycloak's end-session endpoint for the client oauth2-proxy, which has
     no session left to ask about and sends it on to
  3. smarty.signOutReturnUrl (Homepage), whose SSO check shows the sign-in
     page.
If oauth2-proxy has no session any more (its cookie expired or was
deleted), step 2 asks "Do you want to log out?" first. auth.<domain> is the
sso chart's host (its route.subdomain), as in Homepage's account links.
*/}}
{{- define "smarty.signOutUrl" -}}
{{- $sso := printf "https://auth.%s" .Values.global.domain -}}
{{- $realm := required "global.sso.realm is required" .Values.global.sso.realm -}}
{{- $end := printf "%s/realms/%s/protocol/openid-connect/logout?client_id=oauth2-proxy&post_logout_redirect_uri=%s" $sso $realm (urlquery (include "smarty.signOutReturnUrl" .)) -}}
{{- printf "%s/oauth2/sign_out?rd=%s" $sso (urlquery $end) -}}
{{- end }}

{{/*
Homepage's Sign out as an address (Frigate's logout button): Homepage's
account.js (homepage.account) runs its Sign out when it loads with
#sign-out, in the top window, or for the window around it when it loads in
the sidebar's frame. Unlike smarty.signOutUrl, it also makes the apps in
global.sso.signOut.clearStorage forget their logins first.
*/}}
{{- define "smarty.signOutPageUrl" -}}
{{- printf "%s#sign-out" (include "smarty.signOutReturnUrl" .) -}}
{{- end }}

{{/* Where signing out ends: https://<global.sso.signOut.returnTo>.<domain>/ */}}
{{- define "smarty.signOutReturnUrl" -}}
{{- $to := (.Values.global.sso.signOut | default dict).returnTo | default "home" | toString -}}
{{- if not (regexMatch "^[a-z0-9]([-.a-z0-9]*[a-z0-9])?$" $to) -}}
{{- fail (printf "global.sso.signOut.returnTo %q must be a subdomain such as home (Homepage's route.subdomain)" $to) -}}
{{- end -}}
{{- printf "https://%s.%s/" $to .Values.global.domain -}}
{{- end }}

{{/*
Apps in global.sso.signOut.clearStorage keep a login of their own in the
browser. With SSO, their routes (smarty.route) send a POST to this path
through the SSO check and the smarty.forgetMiddleware Middleware (sso
chart), which adds Clear-Site-Data: "storage": a signed-in request empties
what that app's pages stored in this browser. It goes to oauth2-proxy
(answers 202), or to the app itself (forgetToApp: Home Assistant with
route.ssoLogin, which also ends the SSO user's logins it made). Homepage's
Sign out POSTs it on each app before signing out. Only POST: browsers send
the SameSite=Lax SSO cookie with another site's POST neither as a hidden
request nor as a form, so other sites can't trigger it; a plain GET (a
link) gets the app's normal route, without the header.
*/}}
{{- define "smarty.forgetPath" -}}
/.smarty-home/forget
{{- end }}

{{- define "smarty.forgetMiddleware" -}}
sso-clear-storage
{{- end }}

{{/*
The cluster's pod networks as a JSON list: global.podCIDR, always, then
every extra one in global.podCIDRs (the IPv6 one on a dual-stack cluster).
podCIDR can't be left out, so a podCIDRs list that forgets it can't take the
tunnel's own network out of the LAN-only rules.
Usage: {{ include "smarty.podCIDRs" . | fromJsonArray }}
*/}}
{{- define "smarty.podCIDRs" -}}
{{- $g := .Values.global -}}
{{- $extra := $g.podCIDRs | default list -}}
{{- if not (kindIs "slice" $extra) -}}
{{- fail (printf "global.podCIDRs must be a list of extra CIDRs such as [\"2001:db8:42::/56\"], not %v" $extra) -}}
{{- end -}}
{{- $cidrs := list -}}
{{- $cidrs = append $cidrs (toString $g.podCIDR) -}}
{{- range $extra -}}
{{- if . }}{{ $cidrs = append $cidrs (toString .) }}{{ end -}}
{{- end -}}
{{- $cidrs | uniq | toJson -}}
{{- end }}

{{/*
"v4" when the string is an IPv4 CIDR (192.168.1.0/24), "v6" when it is an
IPv6 one (2001:db8::/64), else "". An IPv4-mapped IPv6 subnet (inside
::ffff:0:0/96) gives "": Traefik matches it as the IPv4 one, so
::ffff:0:0/96 would mean every IPv4 address and slip past the IPv4 overlap
checks (smarty.cidrCheck names the IPv4 form instead).
Usage: {{ include "smarty.cidrFamily" "10.42.0.0/16" }}
*/}}
{{- define "smarty.cidrFamily" -}}
{{- $v4 := "^(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])([.](25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])){3}/([0-9]|[12][0-9]|3[0-2])$" -}}
{{- if regexMatch $v4 . }}v4{{ else if eq (include "smarty.ipv6CIDR" .) "v6" }}v6{{ end -}}
{{- end }}

{{/*
"v6" when the string is an IPv6 CIDR as Go (Traefik) parses it, "mapped"
when it is one inside ::ffff:0:0/96 (IPv4-mapped, which Go matches as
IPv4), else "". The address takes 1 to 4 hex digits per group: eight
groups, or at most seven with one "::" (which stands for at least one zero
group). No dotted IPv4 tail.
Usage: {{ include "smarty.ipv6CIDR" "2001:db8::/64" }}
*/}}
{{- define "smarty.ipv6CIDR" -}}
{{- $cidr := splitList "/" (lower .) -}}
{{- if and (eq (len $cidr) 2) (regexMatch "^([0-9]|[1-9][0-9]|1[01][0-9]|12[0-8])$" (last $cidr)) (regexMatch "^[0-9a-f:]+$" (first $cidr)) (not (contains ":::" (first $cidr))) -}}
{{- $halves := splitList "::" (first $cidr) -}}
{{- if le (len $halves) 2 -}}
{{- $left := list -}}
{{- $right := list -}}
{{- if first $halves }}{{ $left = splitList ":" (first $halves) }}{{ end -}}
{{- if and (eq (len $halves) 2) (last $halves) }}{{ $right = splitList ":" (last $halves) }}{{ end -}}
{{- $ok := true -}}
{{- range concat $left $right }}{{ if not (regexMatch "^[0-9a-f]{1,4}$" .) }}{{ $ok = false }}{{ end }}{{ end -}}
{{- $n := add (len $left) (len $right) | int -}}
{{- if and $ok (ternary (le $n 7) (eq $n 8) (eq (len $halves) 2)) -}}
{{- $groups := $left -}}
{{- range until (sub 8 $n | int) }}{{ $groups = append $groups "0" }}{{ end -}}
{{- $groups = concat $groups $right -}}
{{- $zero := true -}}
{{- range slice $groups 0 5 }}{{ if not (regexMatch "^0+$" .) }}{{ $zero = false }}{{ end }}{{ end -}}
{{- if and $zero (eq (index $groups 5) "ffff") (ge (atoi (last $cidr)) 96) }}mapped{{ else }}v6{{ end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Stops the render unless .cidr is a CIDR (smarty.cidrFamily), naming the
value (.key), an example (.example) and, for an IPv4-mapped IPv6 subnet,
the IPv4 form to write instead. .why is appended to the message.
Usage: {{ include "smarty.cidrCheck" (dict "cidr" "10.43.0.0/16" "key" "global.serviceCIDR" "example" "10.43.0.0/16" "why" "") }}
*/}}
{{- define "smarty.cidrCheck" -}}
{{- if not (include "smarty.cidrFamily" .cidr) -}}
{{- if eq (include "smarty.ipv6CIDR" .cidr) "mapped" -}}
{{- fail (printf "%s: %q is an IPv4-mapped IPv6 subnet (inside ::ffff:0:0/96), which Traefik matches as IPv4: write it in IPv4 form, such as %s%s" .key .cidr .example (.why | default "")) -}}
{{- end -}}
{{- fail (printf "%s: %q is not a CIDR such as %s%s" .key .cidr .example (.why | default "")) -}}
{{- end -}}
{{- end }}

{{/*
A list of client subnets from the values (global.lanCIDRs,
global.vpn.subnets) as a JSON list of strings, checked: a list, and every
entry an IPv4 or IPv6 CIDR. Anything else stops the render: a broken rule
would drop the LAN-only routes.
Usage: {{ include "smarty.cidrList" (dict "value" .Values.global.lanCIDRs "key" "global.lanCIDRs" "example" "192.168.1.0/24") | fromJsonArray }}
*/}}
{{- define "smarty.cidrList" -}}
{{- $v := .value | default list -}}
{{- if not (kindIs "slice" $v) -}}
{{- fail (printf "%s must be a list of CIDRs such as [%s], not %v" .key .example $v) -}}
{{- end -}}
{{- $out := list -}}
{{- range $v -}}
{{- $c := toString . -}}
{{- include "smarty.cidrCheck" (dict "cidr" $c "key" $.key "example" $.example) -}}
{{- $out = append $out $c -}}
{{- end -}}
{{- $out | uniq | toJson -}}
{{- end }}

{{/* global.vpn.subnets, checked (smarty.cidrList), as a JSON list. */}}
{{- define "smarty.vpnSubnets" -}}
{{- $vpn := .Values.global.vpn | default dict -}}
{{- if not (kindIs "map" $vpn) -}}
{{- fail (printf "global.vpn must be a map such as {subnets: [10.8.0.0/24]}, not %v" $vpn) -}}
{{- end -}}
{{- include "smarty.cidrList" (dict "value" $vpn.subnets "key" "global.vpn.subnets" "example" "10.8.0.0/24") -}}
{{- end }}

{{/*
Traefik rule matching clients from a list of CIDRs: one gives
ClientIP(`a`), several (ClientIP(`a`) || ClientIP(`b`)). ClientIP uses
the connection's address, never X-Forwarded-For.
Usage: {{ include "smarty.clientIPRule" (list "10.42.0.0/16") }}
*/}}
{{- define "smarty.clientIPRule" -}}
{{- $rules := list -}}
{{- range . }}{{ $rules = append $rules (printf "ClientIP(`%s`)" .) }}{{ end -}}
{{- if eq (len $rules) 1 -}}
{{- first $rules -}}
{{- else -}}
{{- printf "(%s)" (join " || " $rules) -}}
{{- end -}}
{{- end }}

{{/*
Traefik rule matching clients inside the cluster's pod network
(smarty.podCIDRs: global.podCIDR plus global.podCIDRs), as
smarty.clientIPRule writes it. Everything that comes through the Cloudflare
Tunnel arrives from there (the cloudflared pods), so the LAN-only rules
(global.lanDevices, Keycloak's admin console) refuse it in both of
smarty.lanOnlyMatch's modes. A value that isn't a CIDR stops the render: a
broken rule would drop the deny routes.
Usage: {{ include "smarty.podClientIP" . }}
*/}}
{{- define "smarty.podClientIP" -}}
{{- $cidrs := include "smarty.podCIDRs" . | fromJsonArray -}}
{{- range $cidrs -}}
{{- include "smarty.cidrCheck" (dict "cidr" (toString .) "key" "global.podCIDR / global.podCIDRs" "example" "10.42.0.0/16" "why" " (the LAN-only routes refuse the pod network by it)") -}}
{{- end -}}
{{- include "smarty.clientIPRule" $cidrs -}}
{{- end }}

{{/*
Who gets through a LAN-only route (global.lanDevices, Keycloak's admin
console), as two Traefik rule parts in a JSON object: "allow" matches the
clients let in, "deny" exactly everyone else. The routes use
Host(...) && <allow> for the real backend and Host(...) && <deny> for the
priority-10000 403 route, so a request that matches neither (a broken
rule) fails closed. "vpn" true also lets in global.vpn.subnets (a device
with vpn: true); Keycloak's admin console passes false.
  - global.lanCIDRs set (allow-list): allow = from lanCIDRs (plus the VPN
    subnets with vpn) and not from the pod network; deny = !(allow). Any
    other address, such as one an accidental port forward brings in, gets
    403.
  - global.lanCIDRs empty: deny = from the pod network, or from the VPN
    subnets without vpn; allow = !deny. Every other address gets in. With
    no VPN subnets that refuses only the pod network.
The pod network is refused in both modes; smarty.checkNetworks keeps it out
of lanCIDRs and the VPN subnets (IPv4).
Usage: {{ $m := include "smarty.lanOnlyMatch" (dict "ctx" . "vpn" false) | fromJson }} {{ $m.allow }}
*/}}
{{- define "smarty.lanOnlyMatch" -}}
{{- $g := .ctx.Values.global -}}
{{- $pods := include "smarty.podClientIP" .ctx -}}
{{- $lan := include "smarty.cidrList" (dict "value" $g.lanCIDRs "key" "global.lanCIDRs" "example" "192.168.1.0/24") | fromJsonArray -}}
{{- $vpn := include "smarty.vpnSubnets" .ctx | fromJsonArray -}}
{{- if $lan -}}
{{- $allow := $lan -}}
{{- if .vpn }}{{ $allow = concat $lan $vpn | uniq }}{{ end -}}
{{- $a := printf "%s && !%s" (include "smarty.clientIPRule" $allow) $pods -}}
{{- dict "allow" $a "deny" (printf "!(%s)" $a) | toJson -}}
{{- else -}}
{{- $deny := include "smarty.podCIDRs" .ctx | fromJsonArray -}}
{{- if not .vpn }}{{ $deny = concat $deny $vpn | uniq }}{{ end -}}
{{- $d := include "smarty.clientIPRule" $deny -}}
{{- dict "allow" (printf "!%s" $d) "deny" $d | toJson -}}
{{- end -}}
{{- end }}

{{/*
"true" when two IPv4 CIDRs share any address, else "": one contains the
other's network address.
Usage: {{ include "smarty.ipv4Overlap" (dict "a" "10.42.0.0/16" "b" "10.42.8.0/24") }}
*/}}
{{- define "smarty.ipv4Overlap" -}}
{{- if or (include "smarty.ipv4InCIDR" (dict "ip" (first (splitList "/" .b)) "cidr" .a)) (include "smarty.ipv4InCIDR" (dict "ip" (first (splitList "/" .a)) "cidr" .b)) -}}true{{- end -}}
{{- end }}

{{/*
Checks the client networks (checks.yaml): global.lanCIDRs, global.vpn.subnets
and global.serviceCIDR must be CIDRs; no LAN or VPN subnet may overlap the
pod or service network (the LAN-only routes tell those apart by address),
nor a VPN subnet the LAN (vpn: false couldn't keep VPN clients out); with
lanCIDRs, global.lanIP must be inside one of them. Overlaps are compared
for IPv4 only. Renders nothing.
Usage: {{ include "smarty.checkNetworks" . }}
*/}}
{{- define "smarty.checkNetworks" -}}
{{- $g := .Values.global -}}
{{- $lan := include "smarty.cidrList" (dict "value" $g.lanCIDRs "key" "global.lanCIDRs" "example" "192.168.1.0/24") | fromJsonArray -}}
{{- $vpn := include "smarty.vpnSubnets" . | fromJsonArray -}}
{{- $_ := include "smarty.podClientIP" . -}}
{{- $cluster := list -}}
{{- range include "smarty.podCIDRs" . | fromJsonArray -}}
{{- $cluster = append $cluster (dict "cidr" . "what" "the pod network (global.podCIDR / global.podCIDRs)") -}}
{{- end -}}
{{- $svc := toString ($g.serviceCIDR | default "") -}}
{{- if $svc -}}
{{- include "smarty.cidrCheck" (dict "cidr" $svc "key" "global.serviceCIDR" "example" "10.43.0.0/16") -}}
{{- $cluster = append $cluster (dict "cidr" $svc "what" "the service network (global.serviceCIDR)") -}}
{{- end -}}
{{- range $key, $list := dict "global.lanCIDRs" $lan "global.vpn.subnets" $vpn -}}
{{- range $c := $list -}}
{{- if eq (include "smarty.cidrFamily" $c) "v4" -}}
{{- range $cluster -}}
{{- if and (eq (include "smarty.cidrFamily" .cidr) "v4") (include "smarty.ipv4Overlap" (dict "a" $c "b" .cidr)) -}}
{{- fail (printf "%s: %s overlaps %s %s. The LAN-only routes tell LAN and VPN clients from the cluster (which includes the Cloudflare Tunnel) by address: use the subnet the clients really have, outside the cluster's networks" $key $c .what .cidr) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- range $v := $vpn -}}
{{- range $l := $lan -}}
{{- if and (eq (include "smarty.cidrFamily" $v) "v4") (eq (include "smarty.cidrFamily" $l) "v4") (include "smarty.ipv4Overlap" (dict "a" $v "b" $l)) -}}
{{- fail (printf "global.vpn.subnets: %s overlaps global.lanCIDRs %s: VPN clients would count as LAN clients, and vpn: false (and Keycloak's admin console) couldn't keep them out. Give the VPN server a client subnet of its own" $v $l) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if $lan -}}
{{- $lanIP := toString $g.lanIP -}}
{{- $inside := false -}}
{{- if regexMatch "^[0-9]+([.][0-9]+){3}$" $lanIP -}}
{{- range $lan -}}
{{- if and (eq (include "smarty.cidrFamily" .) "v4") (include "smarty.ipv4InCIDR" (dict "ip" $lanIP "cidr" .)) }}{{ $inside = true }}{{ end -}}
{{- end -}}
{{- end -}}
{{- if not $inside -}}
{{- fail (printf "global.lanIP %q is not inside global.lanCIDRs (%s): list the LAN's own subnets there, the node's included" $lanIP (join ", " $lan)) -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
"true" when the IPv4 address ip lies inside the IPv4 CIDR cidr, else "".
Usage: {{ include "smarty.ipv4InCIDR" (dict "ip" "10.42.1.2" "cidr" "10.42.0.0/16") }}
*/}}
{{- define "smarty.ipv4InCIDR" -}}
{{- $net := splitList "/" .cidr -}}
{{- $ip := splitList "." .ip -}}
{{- $base := splitList "." (first $net) -}}
{{- $ipN := add (mul (atoi (index $ip 0)) 16777216) (mul (atoi (index $ip 1)) 65536) (mul (atoi (index $ip 2)) 256) (atoi (index $ip 3)) -}}
{{- $baseN := add (mul (atoi (index $base 0)) 16777216) (mul (atoi (index $base 1)) 65536) (mul (atoi (index $base 2)) 256) (atoi (index $base 3)) -}}
{{- $size := 1 -}}
{{- range until (sub 32 (atoi (last $net)) | int) -}}{{ $size = mul $size 2 }}{{- end -}}
{{- if eq (div $ipN $size) (div $baseN $size) -}}true{{- end -}}
{{- end }}

{{/*
LAN devices outside the cluster (global.lanDevices) that Traefik serves as
https://<subdomain>.<global.domain>: checked, with the defaults filled in,
as a JSON list. Shared by the umbrella chart (the Traefik objects and the
AdGuard names), cloudflared (the LAN-only 404 rules) and homepage (the
links), so all three see the same list. Entries with enabled: false are
left out. Each item has: subdomain, host, object (lan-<subdomain>), name,
address, port, scheme, insecureSkipVerify, serverName, caCert, dialTimeout,
lanOnly, vpn, sso, embed, icon, description, group, path, monitor.
The yes/no fields take true or false (or the strings "true" and "false",
as --set-string gives them) and anything else stops the render, so a quoted
"false" can never switch certificate checks off.
Usage: {{ include "smarty.lanDevices" . | fromJsonArray }}
*/}}
{{- define "smarty.lanDevices" -}}
{{- $g := .Values.global -}}
{{- $ssoGlobal := not (not ($g.sso | default dict).enabled) -}}
{{- $ipRe := "^(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])([.](25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])){3}$" -}}
{{- $keys := list "subdomain" "address" "scheme" "port" "insecureSkipVerify" "serverName" "caCert" "dialTimeout" "lanOnly" "vpn" "sso" "name" "icon" "description" "group" "path" "embed" "monitor" "enabled" -}}
{{- $bools := list "insecureSkipVerify" "lanOnly" "vpn" "sso" "embed" "enabled" -}}
{{- $lanIP := toString $g.lanIP -}}
{{- $vpnSubnets := include "smarty.vpnSubnets" . | fromJsonArray -}}
{{- $podV4 := list -}}
{{- range include "smarty.podCIDRs" . | fromJsonArray -}}
{{- if regexMatch "^[0-9]+([.][0-9]+){3}/[0-9]+$" . -}}{{ $podV4 = append $podV4 . }}{{- end -}}
{{- end -}}
{{- $devices := $g.lanDevices | default list -}}
{{- if not (kindIs "slice" $devices) -}}
{{- fail "global.lanDevices must be a list of devices (see values.yaml)" -}}
{{- end -}}
{{- $out := list -}}
{{- $seen := dict -}}
{{- range $i, $d := $devices -}}
{{- $where := printf "global.lanDevices[%d]" $i -}}
{{- if not (kindIs "map" $d) -}}
{{- fail (printf "%s must be a map with at least subdomain and address" $where) -}}
{{- end -}}
{{- range $k, $v := $d -}}
{{- if not (has $k $keys) -}}
{{- fail (printf "%s: unknown key %q (known: %s)" $where $k (join ", " $keys)) -}}
{{- end -}}
{{- if and (has $k $bools) (not (kindIs "invalid" $v)) (not (has (toString $v) (list "true" "false"))) -}}
{{- fail (printf "%s: %s must be true or false, not %q" $where $k (toString $v)) -}}
{{- end -}}
{{- end -}}
{{- if ne (toString $d.enabled) "false" -}}
{{- $sub := lower (toString ($d.subdomain | default "")) -}}
{{- $where = printf "%s (%s)" $where $sub -}}
{{- if not (regexMatch "^[a-z0-9]([a-z0-9-]{0,57}[a-z0-9])?$" $sub) -}}
{{- fail (printf "%s: subdomain %q must be one DNS label of at most 59 characters: the certificate is *.%s, which covers one level only" $where (toString $d.subdomain) $g.domain) -}}
{{- end -}}
{{- if hasKey $seen $sub -}}
{{- fail (printf "%s: subdomain %q is used by another device" $where $sub) -}}
{{- end -}}
{{- $_ := set $seen $sub true -}}
{{- $addr := toString ($d.address | default "") -}}
{{- if or (not (regexMatch $ipRe $addr)) (hasPrefix "127." $addr) (hasPrefix "169.254." $addr) (hasPrefix "0." $addr) (ge (atoi (first (splitList "." $addr))) 224) -}}
{{- fail (printf "%s: address %q must be the device's IPv4 address on the LAN (not a name, loopback, link-local or multicast address)" $where $addr) -}}
{{- end -}}
{{- if eq $addr $lanIP -}}
{{- fail (printf "%s: address %q is the node's own (global.lanIP): Traefik would hand the LAN the node's host-network ports, which the node's firewall keeps off it" $where $addr) -}}
{{- end -}}
{{- range $podV4 -}}
{{- if eq (include "smarty.ipv4InCIDR" (dict "ip" $addr "cidr" .)) "true" -}}
{{- fail (printf "%s: address %q is inside the pod network %s, not on the LAN" $where $addr .) -}}
{{- end -}}
{{- end -}}
{{- $scheme := toString ($d.scheme | default "http") -}}
{{- if not (has $scheme (list "http" "https")) -}}
{{- fail (printf "%s: scheme %q must be http or https (how Traefik talks to the device)" $where $scheme) -}}
{{- end -}}
{{- $https := eq $scheme "https" -}}
{{- $port := int ($d.port | default (ternary 443 80 $https)) -}}
{{- if or (lt $port 1) (gt $port 65535) -}}
{{- fail (printf "%s: port %v is not a TCP port" $where $d.port) -}}
{{- end -}}
{{- $skip := eq (toString $d.insecureSkipVerify) "true" -}}
{{- $serverName := toString ($d.serverName | default "") -}}
{{- $caCert := toString ($d.caCert | default "") -}}
{{- if not $https -}}
{{- if or $skip $serverName $caCert -}}
{{- fail (printf "%s: insecureSkipVerify, serverName and caCert are for scheme: https only (Traefik talks plain HTTP to this device)" $where) -}}
{{- end -}}
{{- end -}}
{{- if and $caCert (not $serverName) -}}
{{- fail (printf "%s: caCert needs serverName, a name in the device certificate's SAN (without it Traefik checks the certificate against the IP address, which device certificates rarely list)" $where) -}}
{{- end -}}
{{- if and $caCert $skip -}}
{{- fail (printf "%s: set either caCert (check the device's certificate) or insecureSkipVerify (don't check it), not both" $where) -}}
{{- end -}}
{{- if and $serverName (not (regexMatch "^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$" $serverName)) -}}
{{- fail (printf "%s: serverName %q must be a host name" $where $serverName) -}}
{{- end -}}
{{- if and $caCert (not (contains "-----BEGIN CERTIFICATE-----" $caCert)) -}}
{{- fail (printf "%s: caCert must be a PEM certificate (-----BEGIN CERTIFICATE-----)" $where) -}}
{{- end -}}
{{- $dial := toString ($d.dialTimeout | default "5s") -}}
{{- if not (regexMatch "^[0-9]+(ms|s|m)$" $dial) -}}
{{- fail (printf "%s: dialTimeout %q must be a duration such as 5s" $where $dial) -}}
{{- end -}}
{{- $lanOnly := ne (toString $d.lanOnly) "false" -}}
{{- $vpn := eq (toString $d.vpn) "true" -}}
{{- if and $vpn (not $lanOnly) -}}
{{- fail (printf "%s: vpn: true is for LAN-only devices; with lanOnly: false the device is published through the Cloudflare Tunnel to everyone (behind the SSO)" $where) -}}
{{- end -}}
{{- if and $vpn (not $vpnSubnets) -}}
{{- fail (printf "%s: vpn: true lets VPN clients through, but global.vpn.subnets is empty: list the VPN server's client subnet, e.g. [10.8.0.0/24]" $where) -}}
{{- end -}}
{{- if and (eq (toString $d.sso) "true") (not $ssoGlobal) -}}
{{- fail (printf "%s: sso: true asks for the Keycloak sign-in, which global.sso.enabled: false turns off: turn the SSO on, or leave sso out to serve the device with only its own login" $where) -}}
{{- end -}}
{{- $sso := and (ne (toString $d.sso) "false") $ssoGlobal -}}
{{- if and (not $lanOnly) (not $sso) -}}
{{- fail (printf "%s: lanOnly: false publishes the device through the Cloudflare Tunnel, which needs the Keycloak sign-in in front of it (sso: true and global.sso.enabled: true)" $where) -}}
{{- end -}}
{{- $host := printf "%s.%s" $sub (lower (toString $g.domain)) -}}
{{- $out = append $out (dict
  "subdomain" $sub
  "host" $host
  "object" (printf "lan-%s" $sub)
  "name" (toString ($d.name | default $sub))
  "address" $addr
  "port" $port
  "scheme" $scheme
  "insecureSkipVerify" $skip
  "serverName" $serverName
  "caCert" $caCert
  "dialTimeout" $dial
  "lanOnly" $lanOnly
  "vpn" $vpn
  "sso" $sso
  "embed" (eq (toString $d.embed) "true")
  "icon" (toString ($d.icon | default "mdi-lan"))
  "description" (toString ($d.description | default $host))
  "group" (toString ($d.group | default ""))
  "path" (toString ($d.path | default ""))
  "monitor" (toString ($d.monitor | default ""))
) -}}
{{- end -}}
{{- end -}}
{{- toJson $out -}}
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
