{{/*
Name of the Middleware that signs SSO users in to AdGuard (route.ssoLogin),
or empty when it isn't in use: it needs the route (global.enableTraefikRoutes,
route.enabled) and the SSO middleware on it (route.sso, global.sso.enabled).
*/}}
{{- define "adguard.ssoLoginMiddleware" -}}
{{- $r := .Values.route -}}
{{- if and .Values.global.enableTraefikRoutes $r.enabled $r.sso .Values.global.sso.enabled $r.ssoLogin -}}
{{- include "smarty.fullname" . }}-sso-login
{{- end -}}
{{- end }}
