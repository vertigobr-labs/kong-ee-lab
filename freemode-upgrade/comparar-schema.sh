#!/usr/bin/env bash
#
# Compara o schema de dois databases do Postgres deste compose: tabelas,
# colunas, indices, constraints, triggers, funcoes e o registro de migrations
# do Kong (schema_meta). Os dados nao entram na comparacao.
#
# Uso: ./comparar-schema.sh kong_novo kong_limpo
#
# Para cada aspecto, imprime o numero de diferencas e, se houver, as linhas que
# so existem em um dos lados ("<" no primeiro database, ">" no segundo).
# Sai com codigo 1 se houver qualquer diferenca.
#
set -uo pipefail

A="${1:?uso: $0 <database> <database>}"
B="${2:?uso: $0 <database> <database>}"

sql() {
  docker compose exec -T kong-db psql -U kong -d "$1" -tAc "$2" | sort
}

total=0

compara() {
  local aspecto=$1 consulta=$2 dif n
  dif=$(diff <(sql "$A" "$consulta") <(sql "$B" "$consulta") | grep '^[<>]')
  n=$(grep -c . <<<"$dif")
  printf '%-14s %s\n' "$aspecto" "$n"
  [ "$n" -gt 0 ] && sed 's/^/    /' <<<"$dif"
  total=$((total + n))
}

compara tabelas "select table_name from information_schema.tables
                 where table_schema = 'public'"
compara colunas "select table_name || '.' || column_name || ' ' || data_type || ' '
                        || coalesce(column_default, '') || ' ' || is_nullable
                 from information_schema.columns where table_schema = 'public'"
compara indices "select tablename || ' ' || indexdef from pg_indexes
                 where schemaname = 'public'"
compara constraints "select conrelid::regclass || ' ' || conname || ' ' || pg_get_constraintdef(oid)
                     from pg_constraint where connamespace = 'public'::regnamespace"
compara triggers "select event_object_table || ' ' || trigger_name || ' ' || action_timing
                         || ' ' || event_manipulation
                  from information_schema.triggers where trigger_schema = 'public'"
compara funcoes "select proname || ' ' || md5(prosrc) from pg_proc
                 where pronamespace = 'public'::regnamespace"
compara migrations "select subsystem || ' ' || array_to_string(executed, ',') || ' '
                           || coalesce(array_to_string(pending, ','), '')
                    from schema_meta"

[ "$total" -eq 0 ] && echo "nenhuma diferenca" || exit 1
