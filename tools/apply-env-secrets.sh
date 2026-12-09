#!/usr/bin/env bash
# Stores the secrets from the git-ignored .env (see .env.example) in the
# cluster: CLOUDFLARE_DNS_API_TOKEN in kube-system/cloudflare-api-token and
# CLOUDFLARE_TUNNEL_TOKEN in <namespace>/cloudflared-token (key token in
# both). An empty or missing key is skipped. The values go to kubectl through
# stdin, never on a command line; the file is read, not sourced.
#
# Usage, from anywhere (bash, zsh or fish):
#   bash tools/apply-env-secrets.sh [path/to/.env] [namespace]
# Defaults: the repository's .env, namespace smarty-home. DRY_RUN=1 only
# checks with the API server and changes nothing.
#
# A changed token takes effect after a restart:
#   kubectl -n kube-system rollout restart deploy/traefik      (DNS token)
#   kubectl -n smarty-home rollout restart deploy/cloudflared  (tunnel token)
set -euo pipefail

env_file=${1:-"$(cd "$(dirname "$0")/.." && pwd)/.env"}
namespace=${2:-smarty-home}
dry=()
[ "${DRY_RUN:-}" = 1 ] && dry=(--dry-run=server)

[ -f "$env_file" ] || { echo "$env_file not found: copy .env.example to .env and fill it in" >&2; exit 1; }

# value KEY: the last KEY=value line, without surrounding quotes or a CR.
value() {
  local line v=""
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case $line in "$1="*) v=${line#"$1="} ;; esac
  done < "$env_file"
  case $v in \'*\') v=${v:1:${#v}-2} ;; \"*\") v=${v:1:${#v}-2} ;; esac
  printf %s "$v"
}

# store NAMESPACE SECRET KEY
store() {
  local v
  v=$(value "$3")
  if [ -z "$v" ]; then
    echo "skipped $1/$2: $3 is empty in $env_file"
    return
  fi
  kubectl get namespace "$1" >/dev/null 2>&1 || kubectl create namespace "$1" "${dry[@]}"
  # Server-side apply: no last-applied annotation holding a copy of the value.
  printf %s "$v" \
    | kubectl -n "$1" create secret generic "$2" --from-file=token=/dev/stdin --dry-run=client -o yaml \
    | kubectl apply --server-side --field-manager=apply-env-secrets --force-conflicts "${dry[@]}" -f -
}

store kube-system cloudflare-api-token CLOUDFLARE_DNS_API_TOKEN
store "$namespace" cloudflared-token CLOUDFLARE_TUNNEL_TOKEN
