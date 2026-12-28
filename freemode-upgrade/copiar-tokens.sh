#!/usr/bin/env bash
#
# Copia os tokens OAuth do banco do Kong EE 3.4 para um banco criado pelo APIP,
# por SQL, trocando o ws_id pelo workspace "default" do banco de destino.
#
# Uso: ./copiar-tokens.sh
#
# As conexoes vem de duas variaveis, cada uma com o comando psql completo. Os
# padroes apontam para o Postgres deste compose:
#
#   PSQL_ORIGEM="docker compose exec -T kong-db psql -U kong -d kong"
#   PSQL_DESTINO="docker compose exec -T kong-db psql -U kong -d kong_novo"
#
# Em producao, por exemplo:
#
#   PSQL_ORIGEM="psql postgres://kong@banco-atual/kong" \
#   PSQL_DESTINO="psql postgres://kong@banco-novo/kong" ./copiar-tokens.sh
#
# Pre-condicoes no destino: schema criado pelo APIP e configuracao restaurada
# com "deck gateway sync" a partir de um dump com --with-id, para que services
# e credenciais OAuth tenham os mesmos ids da origem.
#
# O script sincroniza, e pode ser rodado quantas vezes for preciso ANTES da
# virada:
#   1. insere os tokens da origem que faltam no destino;
#   2. apaga do destino os tokens que nao existem mais na origem (revogados,
#      renovados ou vencidos).
# Linhas ja vencidas na origem (ttl no passado) sao ignoradas: o Kong nao as
# enxerga. Cada passo roda numa transacao.
#
# NUNCA rode depois da virada: o passo 2 apagaria os tokens emitidos pelo APIP.
#
set -euo pipefail

read -r -a ORIGEM <<<"${PSQL_ORIGEM:-docker compose exec -T kong-db psql -U kong -d kong}"
read -r -a DESTINO <<<"${PSQL_DESTINO:-docker compose exec -T kong-db psql -U kong -d kong_novo}"

VIVOS="ttl IS NULL OR ttl >= now()"

ws_origem=$("${ORIGEM[@]}" -tAc "select count(distinct ws_id) from oauth2_tokens")
if [ "$ws_origem" -gt 1 ]; then
  echo "a origem tem tokens em $ws_origem workspaces; este script so trata um" >&2
  exit 1
fi

ws=$("${DESTINO[@]}" -tAc "select id from workspaces where name = 'default'")
[ -n "$ws" ] || { echo "destino sem workspace default" >&2; exit 1; }

echo "1. inserindo os tokens que faltam no destino"
"${ORIGEM[@]}" -v ON_ERROR_STOP=1 -c "\copy (
  select id, created_at, credential_id, service_id, access_token, refresh_token,
         token_type, expires_in, authenticated_userid, scope, ttl, '$ws'::uuid
    from oauth2_tokens where $VIVOS) to stdout" |
"${DESTINO[@]}" -v ON_ERROR_STOP=1 -q -1 \
  -c "create temp table origem (like oauth2_tokens) on commit drop" \
  -c "\copy origem from stdin" \
  -c "insert into oauth2_tokens select * from origem on conflict do nothing" \
  -c "\echo inseridos: :ROW_COUNT"

echo "2. apagando do destino os tokens que nao existem mais na origem"
"${ORIGEM[@]}" -v ON_ERROR_STOP=1 -c "\copy (
  select id from oauth2_tokens where $VIVOS) to stdout" |
"${DESTINO[@]}" -v ON_ERROR_STOP=1 -q -1 \
  -c "create temp table origem (id uuid primary key) on commit drop" \
  -c "\copy origem from stdin" \
  -c "delete from oauth2_tokens t where not exists (select 1 from origem o where o.id = t.id)" \
  -c "\echo apagados: :ROW_COUNT"

echo "tokens no destino: $("${DESTINO[@]}" -tAc "select count(*) from oauth2_tokens")"
