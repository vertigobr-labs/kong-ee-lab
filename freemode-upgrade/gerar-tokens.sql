-- Gera :n tokens OAuth sinteticos em oauth2_tokens, para reproduzir o volume de
-- producao (milhoes de linhas) e medir o tempo das migrations.
--
-- Uso:
--   docker compose exec -T kong-db psql -U kong -d kong -v n=1000000 < gerar-tokens.sql
--
-- Os tokens apontam para a credencial "cliente123" e para o service "cep", com
-- created_at espalhado pelos ultimos 14 dias e o ttl padrao do plugin oauth2
-- (refresh_token_ttl = 14 dias). Metade tem refresh token, como no fluxo password.

INSERT INTO oauth2_tokens
  (id, created_at, credential_id, service_id, access_token, refresh_token,
   token_type, expires_in, authenticated_userid, scope, ttl, ws_id)
SELECT gen_random_uuid(),
       t.created_at,
       c.id,
       s.id,
       'sint' || md5(random()::text || g),
       CASE WHEN g % 2 = 0 THEN 'sint' || md5(random()::text || g || 'r') END,
       'bearer',
       7200,
       CASE WHEN g % 2 = 0 THEN 'usuario' || (g % 100000) END,
       NULL,
       t.created_at + interval '14 days',
       c.ws_id
FROM generate_series(1, :n) AS g
CROSS JOIN LATERAL (
  SELECT date_trunc('second', now() - random() * interval '14 days') AS created_at
  WHERE g > 0
) AS t
CROSS JOIN (SELECT id, ws_id FROM oauth2_credentials WHERE client_id = 'cliente123') AS c
CROSS JOIN (SELECT id FROM services WHERE name = 'cep') AS s;

ANALYZE oauth2_tokens;

SELECT count(*) AS tokens,
       pg_size_pretty(pg_total_relation_size('oauth2_tokens')) AS tamanho
FROM oauth2_tokens;
