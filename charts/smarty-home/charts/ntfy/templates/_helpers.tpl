{{/*
Data of the ntfy-credentials Secret, as JSON. The Secret and the Deployment's
checksum both render it. Generated values are reused from the existing Secret
(smarty.secretValue / smarty.bcrypt), so it renders the same on every upgrade
until a key is deleted.
Usage: {{ include "ntfy.credentials" . | fromJson }}
*/}}
{{- define "ntfy.credentials" -}}
{{- $c := .Values.credentials -}}
{{- $s := $c.secretName -}}
{{- /* ntfy refuses to start on an entry it can't parse, so check here.
In auth-access ntfy reads "everyone" as anonymous access, not a user. */}}
{{- range $k := list "adminUser" "phoneUser" "publisherUser" }}
{{- $v := toString (index $c $k) }}
{{- if or (not (regexMatch "^[-_.+@a-zA-Z0-9]+$" $v)) (eq $v "everyone") }}
{{- fail (printf "ntfy.credentials.%s %q must be a username of ASCII letters, digits and - _ . + @, other than everyone (ntfy's name for anonymous users)" $k $v) }}
{{- end }}
{{- end }}
{{- if ne 3 (len (list (toString $c.adminUser) (toString $c.phoneUser) (toString $c.publisherUser) | uniq)) }}
{{- fail "ntfy.credentials: adminUser, phoneUser and publisherUser must be three different users" }}
{{- end }}
{{- range $k := list "phoneTopics" "publishTopics" }}
{{- $v := toString (index $c $k) }}
{{- if not (regexMatch "^[-_*A-Za-z0-9]{1,64}$" $v) }}
{{- fail (printf "ntfy.credentials.%s %q must be one topic or wildcard pattern: up to 64 letters, digits, - _ and *" $k $v) }}
{{- end }}
{{- end }}
{{- $d := dict -}}
{{- range $who, $len := dict "admin" 24 "phone" 24 "publisher" 32 }}
{{- $pw := include "smarty.secretValue" (dict "ctx" $ "secret" $s "key" (printf "%s-password" $who) "length" $len) }}
{{- $_ := set $d (printf "%s-password" $who) $pw }}
{{- $_ := set $d (printf "%s-hash" $who) (include "smarty.bcrypt" (dict "ctx" $ "secret" $s "key" (printf "%s-hash" $who) "passwordKey" (printf "%s-password" $who) "password" $pw)) }}
{{- end }}
{{- $tokenEntries := list -}}
{{- range $c.clients }}
{{- $raw := include "smarty.secretValue" (dict "ctx" $ "secret" $s "key" (printf "token-%s" .) "length" 29) }}
{{- /* ntfy tokens are "tk_" + 29 lowercase alphanumerics (32 characters). */}}
{{- $tok := ternary $raw (printf "tk_%s" ($raw | lower)) (hasPrefix "tk_" $raw) }}
{{- $_ := set $d (printf "token-%s" .) $tok }}
{{- $tokenEntries = append $tokenEntries (printf "%v:%s:%s" $c.publisherUser $tok .) }}
{{- end }}
{{- /*
Provisioned by ntfy on every start: comma-separated user:hash:role,
user:topic-pattern:permission and user:token:label entries. Only "user"
roles take ACL entries; the admin can do everything.
*/}}
{{- $_ := set $d "auth-users" (printf "%v:%s:admin,%v:%s:user,%v:%s:user" $c.adminUser (index $d "admin-hash") $c.phoneUser (index $d "phone-hash") $c.publisherUser (index $d "publisher-hash")) }}
{{- $_ := set $d "auth-access" (printf "%v:%v:ro,%v:%v:wo" $c.phoneUser $c.phoneTopics $c.publisherUser $c.publishTopics) }}
{{- $_ := set $d "auth-tokens" (join "," $tokenEntries) }}
{{- toJson $d -}}
{{- end }}
