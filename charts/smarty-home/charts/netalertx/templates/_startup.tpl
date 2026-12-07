{{- define "netalertx.startupScript" -}}
#!/bin/bash
# smarty-home: values NetAlertX must find in app.conf (see the ConfigMap).
conf="${NETALERTX_CONFIG}/app.conf"
[ -f "$conf" ] || exit 0
# set_conf KEY VALUE (VALUE is a Python literal, e.g. 'text' or True). Values
# with a backslash would need doubling; the chart's generated secrets have none.
set_conf() {
  local v=${2//\\/\\\\}
  v=${v//&/\\&}
  v=${v//|/\\|}
  if grep -q "^$1=" "$conf"; then
    sed -i "s|^$1=.*|$1=$v|" "$conf"
  else
    printf '%s=%s\n' "$1" "$2" >> "$conf"
  fi
}
set_conf TIMEZONE "'{{ .Values.global.timezone }}'"
set_conf LOG_LEVEL "'{{ .Values.logLevel }}'"
if [ -n "${MQTT_PASSWORD:-}" ]; then set_conf MQTT_PASSWORD "'$MQTT_PASSWORD'"; fi
if [ -n "${NTFY_TOKEN:-}" ]; then set_conf NTFY_TOKEN "'$NTFY_TOKEN'"; fi
if [ -n "${SMARTY_API_TOKEN:-}" ]; then set_conf API_TOKEN "'$SMARTY_API_TOKEN'"; fi
if [ -n "${UI_PASSWORD_SHA256:-}" ]; then
  set_conf SETPWD_enable_password True
  set_conf SETPWD_password "'$UI_PASSWORD_SHA256'"
fi
exit 0
{{- end }}
