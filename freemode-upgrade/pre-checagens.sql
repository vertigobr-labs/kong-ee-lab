-- Pre-checagens, somente leitura, no banco do Kong EE 3.4 antes da migracao.
--
-- Uso:
--   docker compose exec -T kong-db psql -U kong -d kong < pre-checagens.sql

\echo '== tokens OAuth: volume e quanto ja expirou'
SELECT count(*)                                              AS total,
       count(*) FILTER (WHERE ttl < now())                   AS linha_vencida,
       count(*) FILTER (WHERE ttl IS NULL)                   AS sem_ttl,
       count(*) FILTER (WHERE created_at + expires_in * interval '1 second' < now()
                          AND refresh_token IS NOT NULL
                          AND (ttl IS NULL OR ttl >= now())) AS so_refresh_vivo,
       pg_size_pretty(pg_total_relation_size('oauth2_tokens')) AS tamanho
FROM oauth2_tokens;

\echo '== rotas e services com protocolos ws/wss (nao existem no OSS)'
SELECT 'route' AS entidade, name, protocols::text FROM routes
 WHERE protocols && ARRAY['ws', 'wss']
UNION ALL
SELECT 'service', name, protocol FROM services
 WHERE protocol IN ('ws', 'wss');

\echo '== plugins com protocolos ws/wss (corrigir no APIP depois da migracao)'
SELECT name, count(*) FROM plugins
 WHERE protocols && ARRAY['ws', 'wss']
 GROUP BY name ORDER BY name;

\echo '== plugins em uso (todos precisam existir no APIP)'
SELECT name, count(*) FROM plugins GROUP BY name ORDER BY name;

\echo '== entidades Enterprise com dados (em free mode, tudo deve ser zero)'
SELECT (SELECT count(*) FROM workspaces) - 1 AS workspaces_extras,
       (SELECT count(*) FROM consumer_groups) AS consumer_groups,
       (SELECT count(*) FROM rbac_users)      AS rbac_users,
       (SELECT count(*) FROM licenses)        AS licenses;

\echo '== dados em colunas Enterprise de tabelas comuns (o APIP as ignora; em free mode, zero)'
SELECT (SELECT count(*) FROM consumers WHERE type <> 0)                  AS consumers_nao_proxy,
       (SELECT count(*) FROM plugins WHERE ordering IS NOT NULL)         AS plugins_com_ordering,
       (SELECT count(*) FROM plugins WHERE consumer_group_id IS NOT NULL) AS plugins_de_consumer_group;

\echo '== timeout de statement configurado no servidor (0 = sem limite)'
SHOW statement_timeout;
