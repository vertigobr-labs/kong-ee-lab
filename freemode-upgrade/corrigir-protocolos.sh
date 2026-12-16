#!/usr/bin/env bash
#
# Remove os protocolos ws/wss dos plugins, pela Admin API do APIP.
#
# Uso: ./corrigir-protocolos.sh http://localhost:9001
#
# Requer: curl, jq
#
# Plugins criados no Kong Enterprise guardam "ws" e "wss" em protocols. O APIP
# (core Kong OSS) carrega e executa esses plugins, mas recusa qualquer PATCH
# neles enquanto os dois protocolos estiverem la ("protocols.5: expected one
# of: grpc, grpcs, http, https"). O PATCH feito aqui revalida a configuracao
# inteira, e assim tambem descarta campos so do Enterprise que ficaram no
# banco, como o config.persistent_refresh_token do oauth2.
#
set -euo pipefail

ADMIN="${1:?uso: $0 <url da Admin API>}"

url="/plugins?size=1000"
while [ "$url" != null ]; do
  pagina=$(curl -sf "$ADMIN$url")
  echo "$pagina" | jq -c '.data[]
    | select(.protocols | index("ws") or index("wss"))
    | {id, name, protocols: (.protocols - ["ws", "wss"])}'
  url=$(echo "$pagina" | jq -r .next)
done | while read -r p; do
  id=$(jq -r .id <<<"$p")
  curl -s -X PATCH "$ADMIN/plugins/$id" -H 'Content-Type: application/json' \
    -d "$(jq -c '{protocols}' <<<"$p")" | jq -c '{name, protocols, message}'
done
