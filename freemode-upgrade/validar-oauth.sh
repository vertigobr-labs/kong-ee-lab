#!/usr/bin/env bash
#
# Valida os tokens OAuth do roteiro contra um dos lados da virada.
#
# Uso: ./validar-oauth.sh blue                # Kong EE 3.4, banco original (8000/8443)
#      ./validar-oauth.sh green               # VeeCode APIP, banco novo    (9000/9443)
#      ./validar-oauth.sh green sincronizado  # green, depois de uma sincronizacao final
#                                             # dos tokens com o copiar-tokens.sh
#
# Com "sincronizado", o green deve se comportar como o blue: o token emitido no
# intervalo vale e o revogado nao.
#
# Requer: curl, jq, e os arquivos token-*.json gerados no README.
#
# Os tokens e o que se espera de cada um em cada lado:
#
#   token-cc.json         client_credentials, emitido no 3.4 ANTES da copia
#   token-pw.json         password (com refresh token), emitido ANTES da copia
#   token-revogado.json   emitido ANTES da copia e revogado no 3.4 DEPOIS dela
#   token-intervalo.json  emitido no 3.4 DEPOIS da copia
#
# No green o script tambem troca o refresh token por um par novo e grava o par
# em token-pw-green.json, que passa a ser usado nas rodadas seguintes no green
# (o refresh invalida o par antigo no banco do green, mas nao no do blue). No
# blue o refresh nao e exercitado, para nao divergir os dois bancos.
#
set -uo pipefail

LADO="${1:?uso: $0 blue|green [sincronizado]}"
MODO="${2:-}"
ROTA=/cep/20020080/json

case "$LADO" in
  blue)  HTTP=localhost:8000; HTTPS=localhost:8443; ESPERA_REVOGADO=401; ESPERA_INTERVALO=200 ;;
  green) HTTP=localhost:9000; HTTPS=localhost:9443; ESPERA_REVOGADO=200; ESPERA_INTERVALO=401 ;;
  *) echo "lado invalido: $LADO (use blue ou green)" >&2; exit 2 ;;
esac
if [ "$MODO" = sincronizado ]; then
  ESPERA_REVOGADO=401; ESPERA_INTERVALO=200
elif [ -n "$MODO" ]; then
  echo "modo invalido: $MODO (use sincronizado ou nada)" >&2; exit 2
fi

falhas=0

confere() {
  local descricao=$1 esperado=$2 obtido=$3
  if [ "$obtido" = "$esperado" ]; then
    printf 'ok    %-58s %s\n' "$descricao" "$obtido"
  else
    printf 'FALHA %-58s %s (esperado %s)\n' "$descricao" "$obtido" "$esperado"
    falhas=$((falhas + 1))
  fi
}

status_com() {
  curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $1" "$HTTP$ROTA"
}

token_de() {
  jq -r "${2:-.access_token}" "$1"
}

confere "sem token" 401 \
  "$(curl -s -o /dev/null -w '%{http_code}' "$HTTP$ROTA")"
confere "token invalido" 401 "$(status_com nao-existe)"
confere "client_credentials emitido antes da copia" 200 \
  "$(status_com "$(token_de token-cc.json)")"
PW=token-pw.json
PW_DESC="password emitido antes da copia"
if [ "$LADO" = green ] && [ -f token-pw-green.json ]; then
  PW=token-pw-green.json
  PW_DESC="password, par renovado no green"
fi
confere "$PW_DESC" 200 "$(status_com "$(token_de $PW)")"
if [ -f token-intervalo.json ]; then
  confere "revogado no 3.4 depois da copia" "$ESPERA_REVOGADO" \
    "$(status_com "$(token_de token-revogado.json)")"
  confere "emitido no 3.4 depois da copia" "$ESPERA_INTERVALO" \
    "$(status_com "$(token_de token-intervalo.json)")"
else
  echo "--    tokens do intervalo ainda nao criados: testes pulados"
fi

novo=$(curl -sk "https://$HTTPS/cep/oauth2/token" -d grant_type=client_credentials \
  -d client_id=cliente123 -d client_secret=segredo456 | jq -r '.access_token // empty')
confere "emissao de token novo (client_credentials)" sim "$([ -n "$novo" ] && echo sim || echo nao)"
[ -n "$novo" ] && confere "uso do token novo" 200 "$(status_com "$novo")"

if [ "$LADO" = green ]; then
  par=$(curl -sk "https://$HTTPS/cep/oauth2/token" -d grant_type=refresh_token \
    -d client_id=cliente123 -d client_secret=segredo456 \
    -d refresh_token="$(token_de $PW .refresh_token)")
  if [ -n "$(jq -r '.access_token // empty' <<<"$par")" ]; then
    confere "refresh: $PW_DESC" sim sim
    echo "$par" > token-pw-green.json
    confere "uso do token obtido pelo refresh" 200 "$(status_com "$(token_de token-pw-green.json)")"
  else
    confere "refresh: $PW_DESC" sim "nao: $par"
  fi
fi

echo
if [ "$falhas" -eq 0 ]; then
  echo "$LADO: todos os testes passaram"
else
  echo "$LADO: $falhas teste(s) falharam"
  exit 1
fi
