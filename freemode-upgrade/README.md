# Kong EE 3.4 em free mode → VeeCode APIP, preservando os tokens OAuth <!-- omit in toc -->

Roteiro de migração de um Kong Gateway **Enterprise 3.4 LTS rodando em "free mode"** para o
**VeeCode APIP 3.10.0-veecode.13**, sem perder os tokens OAuth 2.0 já emitidos e com rollback
imediato.

A migração anda em duas direções ao mesmo tempo:

- um **upgrade de release**, do 3.4 para o 3.9;
- um **downgrade de edição**, do schema Enterprise para o do Kong OSS.

O `kong migrations up` sabe subir de release, mas não sabe descer de edição. Por isso o roteiro
separa as duas coisas: primeiro o próprio Kong Enterprise 3.9 sobe o banco de release, depois o
APIP assume esse banco e aplica o pouco que falta do lado OSS.

Tudo acontece sobre uma **cópia** do banco, com os dois gateways lado a lado (blue-green). O
3.4 e o banco original não são tocados, e o rollback é só voltar o tráfego.

- [Contexto](#contexto)
- [Pré-requisitos](#pré-requisitos)
- [Etapa 1: Kong EE 3.4 em free mode (blue)](#etapa-1-kong-ee-34-em-free-mode-blue)
- [Etapa 2: pré-checagens e backup](#etapa-2-pré-checagens-e-backup)
- [Etapa 3: cópia do banco](#etapa-3-cópia-do-banco)
- [Etapa 4: migrations do Kong EE 3.9 na cópia](#etapa-4-migrations-do-kong-ee-39-na-cópia)
- [Etapa 5: downgrade de edição com o APIP](#etapa-5-downgrade-de-edição-com-o-apip)
- [Etapa 6: APIP no ar (green) e teste dos tokens](#etapa-6-apip-no-ar-green-e-teste-dos-tokens)
- [Etapa 7: virada e rollback](#etapa-7-virada-e-rollback)
- [Volume e tempo](#volume-e-tempo)
- [O que fica no banco](#o-que-fica-no-banco)
- [Por que passar pelo 3.9](#por-que-passar-pelo-39)
- [Alternativas: recriar o banco com o decK](#alternativas-recriar-o-banco-com-o-deck)
- [A mesma coisa em Kubernetes](#a-mesma-coisa-em-kubernetes)
- [Limpeza](#limpeza)

## Contexto

O "free mode" do Kong Gateway Enterprise, que é rodar a imagem Enterprise sem licença, foi
**removido na versão 3.10**. A linha **3.4** é a última LTS com free mode. A linha **3.9** também
tem free mode, mas não é LTS, e a última tag publicada dela é `3.9.1.2`.

O [VeeCode APIP](https://hub.docker.com/r/veecode/kong) é uma distribuição endurecida do Kong
Gateway **OSS**, mantida pela Vertigo: imagens multi-arch baseadas em RHEL 10, RPMs assinados e um
gate de segurança via SBOM. A numeração das versões começa em 3.10, mas **o core é o Kong OSS
3.9**, com as correções da VeeCode por cima, e o schema de banco é o do OSS 3.9. Por isso o 3.9 é
o ponto de encontro natural entre as duas edições.

Versões usadas neste roteiro:

| Papel | Imagem |
| --- | --- |
| Origem (blue) | `kong/kong-gateway:3.4.3.30` |
| Etapa intermediária, só migrations | `kong/kong-gateway:3.9.1.2` |
| Destino (green) | `veecode/kong:3.10.0-veecode.13` |
| Banco | `postgres:17` |

O compose sobe um único Postgres com dois databases: `kong`, o "de produção", usado pelo 3.4, e
`kong_novo`, a cópia que vai para o APIP. Os gateways ficam em portas diferentes:

| Lado | Proxy | Proxy TLS | Admin API |
| --- | --- | --- | --- |
| blue (EE 3.4) | 8000 | 8443 | 8001 |
| green (APIP) | 9000 | 9443 | 9001 |

## Pré-requisitos

- Docker Desktop (OSX/Windows) ou Docker CE (Linux), com o plugin `docker compose`
- [decK](https://docs.konghq.com/deck/) (testado com a v1.62.0)
- `curl` e `jq`
- [yq](https://github.com/mikefarah/yq) v4 (o da mikefarah, não o wrapper Python de mesmo nome),
  usado pelo `clean-enterprise.sh`

## Etapa 1: Kong EE 3.4 em free mode (blue)

```sh
docker compose up -d kong34
curl -s localhost:8001/ | jq -c '{version, edition, license}'
# {"version":"3.4.3.30","edition":"enterprise","license":null}
```

Crie uma rota protegida pelo plugin `oauth2`. O plugin `request-termination` faz o papel do
upstream e responde 200, para que o laboratório não dependa de nenhum serviço externo. Ele roda
depois do `oauth2`, então só responde se o token for aceito.

```sh
A=localhost:8001
curl -s -X POST $A/services -d name=cep -d url=http://upstream.invalid
curl -s -X POST $A/services/cep/routes -d name=cep-route -d 'paths[]=/cep'
curl -s -X POST $A/routes/cep-route/plugins -d name=oauth2 \
  -d config.enable_client_credentials=true -d config.enable_password_grant=true \
  -d config.provision_key=provisao123
curl -s -X POST $A/routes/cep-route/plugins -d name=request-termination \
  -d config.status_code=200 -d config.message=ok
curl -s -X POST $A/consumers -d username=app1
curl -s -X POST $A/consumers/app1/oauth2 -d name=app1-oauth -d client_id=cliente123 \
  -d client_secret=segredo456 -d 'redirect_uris[]=http://localhost/cb'
```

Emita os tokens que vão acompanhar toda a migração: dois pelo fluxo `client_credentials` e um
pelo fluxo `password`, que também traz um refresh token. O endpoint `/oauth2/token` só responde em
HTTPS.

```sh
T=https://localhost:8443/cep/oauth2/token
curl -sk $T -d grant_type=client_credentials \
  -d client_id=cliente123 -d client_secret=segredo456 > token-cc.json
curl -sk $T -d grant_type=client_credentials \
  -d client_id=cliente123 -d client_secret=segredo456 > token-revogado.json
curl -sk $T -d grant_type=password -d provision_key=provisao123 \
  -d authenticated_userid=usuario42 \
  -d client_id=cliente123 -d client_secret=segredo456 > token-pw.json

curl -s -o /dev/null -w "%{http_code}\n" localhost:8000/cep/20020080/json   # 401
curl -s -H "Authorization: Bearer $(jq -r .access_token token-cc.json)" \
  localhost:8000/cep/20020080/json                                          # {"message":"ok"}
```

Se o pedido de token voltar `404 no Route matched`, espere alguns segundos: o router ainda não
incorporou a rota recém-criada.

Cada token é uma linha da tabela `oauth2_tokens`, amarrada ao service e à credencial do consumer.
Com a configuração padrão do plugin, o access token vale 2 horas (`expires_in: 7200`), mas a linha
fica no banco por 14 dias (`ttl`, que segue o `refresh_token_ttl`), mesmo no fluxo
`client_credentials`, que não tem refresh token. É por isso que a tabela cresce tanto em produção.

Para reproduzir esse volume, gere tokens sintéticos direto no banco. Com 5 milhões de linhas a
tabela passa de 2 GB; 1 milhão já basta para ver o comportamento, e é bem mais rápido:

```sh
docker compose exec -T kong-db psql -U kong -d kong -v n=5000000 < gerar-tokens.sql
```

## Etapa 2: pré-checagens e backup

Antes de tudo, rode as pré-checagens no banco de produção. São só consultas:

```sh
docker compose exec -T kong-db psql -U kong -d kong < pre-checagens.sql
```

O que olhar no resultado:

- **Volume de tokens**, e quanto dele já venceu. Linhas com `ttl` no passado já são invisíveis
  para o Kong e só esperam a limpeza; linhas sem `ttl` nunca são limpas.
- **Rotas e services com `ws`/`wss`**. WebSocket como protocolo de rota é recurso Enterprise; o
  APIP não serve essas rotas. Se a consulta devolver algo, é preciso decidir o destino delas
  antes da migração.
- **Plugins com `ws`/`wss`**. Plugins criados no Enterprise guardam esses protocolos. O APIP os
  executa normalmente, mas recusa editá-los até que sejam corrigidos (etapa 6).
- **Plugins em uso**. Todos precisam existir no APIP. Em free mode o Enterprise não carrega
  plugins Enterprise, então a lista costuma ser só de plugins OSS.
- **Entidades Enterprise** (workspaces extras, consumer groups, RBAC, licenças). Em free mode,
  tudo zero.
- **Dados em colunas Enterprise de tabelas comuns**: consumers que não são de proxy
  (`consumers.type` diferente de `0`), plugins com ordem dinâmica (`plugins.ordering`) ou
  ligados a consumer group (`plugins.consumer_group_id`). O APIP ignora essas colunas (veja
  [O que fica no banco](#o-que-fica-no-banco)). Em free mode, também zero.
- **`statement_timeout`** do servidor. No RDS ele vem do parameter group, e um valor baixo
  derruba uma migration longa independentemente das opções do `kong`.

Depois, o backup da configuração com o decK:

```sh
deck gateway dump --kong-addr http://localhost:8001 -o kong.yaml
grep -c access_token kong.yaml   # 0
```

O dump traz a credencial OAuth do consumer, com `client_id` e `client_secret`, mas **nenhum
token**: o decK não exporta `oauth2_tokens`. Este arquivo é um backup da configuração, não dos
tokens. Os tokens vêm na cópia do banco.

## Etapa 3: cópia do banco

```sh
docker compose exec -T kong-db createdb -U kong kong_novo
docker compose exec -T kong-db sh -c \
  'pg_dump -U kong -Fc kong | pg_restore -U kong -d kong_novo --no-owner'
docker compose exec -T kong-db psql -U kong -d kong_novo -tAc "select count(*) from oauth2_tokens"
```

Em produção, no RDS, o equivalente é restaurar um snapshot numa instância nova. Uma instância
restaurada de snapshot carrega os blocos do disco sob demanda, a partir do S3: as primeiras
leituras de uma tabela grande são bem mais lentas do que serão depois. Leve isso em conta ao
medir o tempo das migrations no ensaio.

**A partir daqui começa o intervalo entre a cópia e a virada.** Para ver o efeito dele nos tokens,
emita um token novo no 3.4 e revogue um dos antigos:

```sh
curl -sk $T -d grant_type=client_credentials \
  -d client_id=cliente123 -d client_secret=segredo456 > token-intervalo.json

id=$(curl -s "localhost:8001/oauth2_tokens/$(jq -r .access_token token-revogado.json)" | jq -r .id)
curl -s -o /dev/null -w "%{http_code}\n" -X DELETE localhost:8001/oauth2_tokens/$id   # 204
```

O lado blue continua íntegro: o token do intervalo vale e o revogado não.

```sh
./validar-oauth.sh blue
```

## Etapa 4: migrations do Kong EE 3.9 na cópia

O serviço `kong39` do compose é a imagem `kong/kong-gateway:3.9.1.2` apontando para `kong_novo`.
Ele nunca sobe como gateway nem recebe tráfego: só roda migrations.

```sh
docker compose run --rm kong39 kong migrations list
docker compose run --rm kong39 kong migrations up     --db-timeout 7200 --lock-timeout 14400
docker compose run --rm kong39 kong migrations finish --db-timeout 7200 --lock-timeout 14400
docker compose run --rm kong39 kong migrations list
```

O `up` aplica 31 migrations, das quais 18 ficam pendentes para o `finish`. No fim, o `list`
mostra `Database is up-to-date`. Em scripts, note que o `kong migrations list` sai com código 5
quando há migrations pendentes ou novas.

As duas opções valem para `up` e `finish`:

- `--db-timeout`, em segundos, substitui o `pg_timeout` do `kong.conf` durante o comando: é o
  tempo máximo de cada operação no banco. O padrão é 60 s.
- `--lock-timeout`, em segundos, é o tempo que outros nós esperam pelo nó que está migrando, e
  também a validade do lock que esse nó segura. Uma migration mais longa que ele perde o lock no
  meio. O padrão também é 60 s.

Nenhuma das migrations entre o 3.4 e o 3.9 toca a tabela `oauth2_tokens` (veja
[Volume e tempo](#volume-e-tempo)). Os timeouts maiores são uma margem de segurança, não o
remédio para um passo sabidamente lento.

Em produção, o mesmo comando pode rodar de um container avulso ou da CLI do Kong instalada em
qualquer máquina com acesso ao banco novo, desde que as variáveis `KONG_PG_*` apontem para ele.
**Confira duas vezes que não apontam para o banco original.**

## Etapa 5: downgrade de edição com o APIP

O serviço `apip-cli` é a imagem do APIP apontando para `kong_novo`. Sobre um banco Enterprise 3.9,
ela encontra duas migrations do core OSS que o Enterprise numera de outro jeito:

```sh
docker compose run --rm apip-cli kong migrations list
# New migrations available:
# core: 014_230_to_270, 015_270_to_280

docker compose run --rm apip-cli kong migrations up     --db-timeout 7200 --lock-timeout 14400
docker compose run --rm apip-cli kong migrations finish --db-timeout 7200 --lock-timeout 14400
```

As duas são inofensivas: a `014` acrescenta a coluna `services.enabled` se ela não existir, e a
`015` cria a tabela `vaults_beta`, sem dados. Nenhuma toca os tokens. Um `kong migrations
bootstrap` aqui responderia `Database already bootstrapped`, e é seguro.

É só isso que o downgrade de edição faz no banco: nada é removido. As tabelas Enterprise, as
colunas Enterprise acrescentadas a tabelas comuns e os registros de migrations Enterprise ficam
lá, sem uso (veja [O que fica no banco](#o-que-fica-no-banco)). É esse reaproveitamento que
preserva os tokens: eles nunca saem da tabela `oauth2_tokens`.

Um dump e restauração da configuração com o decK, no lugar deste passo, daria um banco limpo,
mas sem nenhum token (veja [Alternativas](#alternativas-recriar-o-banco-com-o-deck)).

## Etapa 6: APIP no ar (green) e teste dos tokens

```sh
docker compose --profile green up -d apip
curl -s localhost:9001/ | jq -c '{version, edition}'
# {"version":"3.10.0-veecode.13","edition":"community"}
```

O teste dos tokens OAuth é o que valida a migração. O `validar-oauth.sh` confere cada token contra
o que se espera do lado green:

```sh
./validar-oauth.sh green
```

```pre
ok    sem token                                                  401
ok    token invalido                                             401
ok    client_credentials emitido antes da copia                  200
ok    password emitido antes da copia                            200
ok    revogado no 3.4 depois da copia                            200
ok    emitido no 3.4 depois da copia                             401
ok    emissao de token novo (client_credentials)                 sim
ok    uso do token novo                                          200
ok    refresh: password emitido antes da copia                   sim
ok    uso do token obtido pelo refresh                           200

green: todos os testes passaram
```

Ou seja:

- os tokens emitidos pelo Enterprise antes da cópia **continuam válidos** no APIP, inclusive o
  refresh token, que gera um par novo normalmente (gravado em `token-pw-green.json`, usado nas
  rodadas seguintes do script no green);
- o APIP emite e aceita tokens novos com a mesma credencial;
- o token **emitido no intervalo** não existe no banco novo: esse cliente vai receber 401 e
  precisar se autenticar de novo;
- o token **revogado no intervalo** voltou a valer, porque a revogação aconteceu só no banco
  original.

Os dois últimos são o custo do intervalo entre a cópia e a virada, e o motivo para mantê-lo curto.

Confira também o volume, que deve bater com o da cópia:

```sh
docker compose exec -T kong-db psql -U kong -d kong_novo -tAc "select count(*) from oauth2_tokens"
```

**Corrija os protocolos dos plugins antes de abrir o tráfego.** Os plugins criados no Enterprise
trouxeram `ws` e `wss`, e o APIP recusa qualquer alteração neles:

```sh
P=$(curl -s localhost:9001/plugins | jq -r '.data[]|select(.name=="oauth2")|.id')
curl -s -X PATCH localhost:9001/plugins/$P -d config.token_expiration=7200 | jq .message
# "2 schema violations (protocols.5: expected one of: grpc, grpcs, http, https; ...)"
```

O plugin funciona, mas a primeira mudança de configuração depois da virada falharia, e um `deck
gateway sync` também. O `corrigir-protocolos.sh` remove os dois protocolos de cada plugin pela
Admin API:

```sh
./corrigir-protocolos.sh http://localhost:9001
curl -s -X PATCH localhost:9001/plugins/$P -d config.token_expiration=7200 | jq .message
# null
```

O `PATCH` revalida a configuração inteira, e com isso também descarta o
`config.persistent_refresh_token`, campo do `oauth2` Enterprise que tinha ficado no banco. Se a
instalação de origem usava `persistent_refresh_token: true`, o comportamento muda: no APIP, cada
uso do refresh token o substitui por um novo.

Por fim, confira que a configuração no APIP é a mesma do backup. O dump do Enterprise precisa
passar antes pelo `clean-enterprise.sh`, que tira dele o que o OSS não aceita (os mesmos
`ws`/`wss` e o `persistent_refresh_token`):

```sh
./clean-enterprise.sh kong.yaml > kong-oss.yaml
deck gateway diff kong-oss.yaml --kong-addr http://localhost:9001
# Summary:
#   Created: 0
#   Updated: 0
#   Deleted: 0
```

## Etapa 7: virada e rollback

No laboratório, "virar o tráfego" é passar a chamar a porta 9000 em vez da 8000. Em produção, é
trocar o destino no balanceador ou no DNS, como em qualquer blue-green.

O lado blue segue intacto durante e depois da virada, e é isso que torna o rollback trivial:

```sh
./validar-oauth.sh blue
```

O rollback é voltar o tráfego para o 3.4. O que se perde nesse caso é o que aconteceu no APIP
depois da virada: tokens emitidos ou renovados lá não existem no banco original, e esses clientes
precisam se autenticar de novo.

Cuidados com o intervalo entre a cópia e a virada:

- tokens emitidos nesse intervalo não estarão no banco novo, e esses usuários precisarão se
  autenticar de novo;
- tokens revogados nesse intervalo voltarão a valer no banco novo;
- refresh tokens usados nesse intervalo também: o cliente fica com um par que só existe no banco
  original, e precisa se autenticar de novo;
- alterações de configuração, inclusive criação de consumers e credenciais, devem ficar
  congeladas.

## Volume e tempo

Medido neste laboratório, com 5 milhões de tokens (2,3 GB na tabela `oauth2_tokens`), em um
Postgres local. Os tempos dos comandos `kong` incluem cerca de 1,5 s de partida do container:

| Passo | Tempo |
| --- | --- |
| `deck gateway dump` | < 1 s |
| `pg_dump` \| `pg_restore` da cópia | 57 s |
| `kong migrations up` do EE 3.9 | 3 s |
| `kong migrations finish` do EE 3.9 | 2 s |
| `kong migrations up` do APIP | 1 s |
| `kong migrations finish` do APIP | 2 s |

Com `log_min_duration_statement = 300` no Postgres, nenhum statement das migrations passou de
300 ms. Nenhuma migration do 3.4 até o 3.9 toca `oauth2_tokens`: as do plugin `oauth2` são as
mesmas nas duas versões, e as do core e do Enterprise não mexem na tabela. A do APIP também não.

O passo que cresce com o volume de tokens é a **cópia do banco**, não as migrations. Se uma
migration estoura o tempo com milhões de tokens, a causa provável está fora dela: o
`statement_timeout` do servidor, a latência até o banco, ou uma instância recém-restaurada de
snapshot que ainda está carregando os blocos do disco. O ensaio com o volume real é o que separa
essas hipóteses.

## O que fica no banco

Para ver o que sobra, compare o banco migrado com um criado do zero pelo APIP:

```sh
docker compose exec -T kong-db createdb -U kong kong_limpo
docker compose run --rm -e KONG_PG_DATABASE=kong_limpo apip-cli kong migrations bootstrap

sql() { docker compose exec -T kong-db psql -U kong -d "$1" -tAc "$2"; }

# tabelas: as que só existem no banco migrado
diff <(sql kong_novo "select table_name from information_schema.tables
                      where table_schema = 'public'" | sort) \
     <(sql kong_limpo "select table_name from information_schema.tables
                       where table_schema = 'public'" | sort) | grep '^[<>]'

# colunas: só nas tabelas que os dois bancos têm
comuns=$(sql kong_limpo "select string_agg(quote_literal(table_name), ',')
                         from information_schema.tables where table_schema = 'public'")
colunas() {
  sql "$1" "select table_name || '.' || column_name || ' ' || data_type
            from information_schema.columns
            where table_schema = 'public' and table_name in ($comuns)" | sort
}
diff <(colunas kong_novo) <(colunas kong_limpo) | grep '^[<>]'
```

O que aparece, medido neste laboratório:

**Tabelas.** O banco migrado tem **91 tabelas**, contra **35** do banco limpo. As 35 do limpo
existem no migrado; as outras 56 são Enterprise e o APIP nunca as lê nem limpa: `rbac_*`,
`workspace_entities`, `workspace_entity_counters`, `licenses`, `license_data`, `audit_*`,
`consumer_group_*`, `vitals_*`, `keyring_*`, `developers`, `admins` e outras. A `vaults_beta`,
criada pela migration `015` do APIP, também é sobra.

Atenção a uma exceção que confunde: a tabela `workspaces` **não** é vestígio Enterprise. Ela
existe também no schema do Kong OSS, com uma linha (o workspace `default`).

**Colunas Enterprise em tabelas comuns.** O APIP ignora todas, mas algumas guardam significado
que se perde no downgrade:

| Coluna | No Enterprise | No APIP |
| --- | --- | --- |
| `consumers.type` (e o índice `consumers_type_idx`) | separa consumers de proxy (`0`) de developers do Dev Portal e admins do Kong Manager | ignorada: todo consumer vira consumer de proxy |
| `consumers.username_lower` | busca de username sem diferenciar maiúsculas | ignorada; consumers novos ficam com ela nula |
| `plugins.ordering` | ordem dinâmica de execução dos plugins | ignorada: vale a ordem padrão, por prioridade |
| `plugins.consumer_group_id` | plugin aplicado a um consumer group | ignorada |
| `parameters.updated_at` | data de atualização | ignorada |

Em free mode as três que importam costumam estar vazias, porque Dev Portal, Kong Manager com
RBAC, ordem dinâmica e consumer groups são recursos licenciados. As
[pré-checagens](#etapa-2-pré-checagens-e-backup) confirmam isso no banco de produção. Se alguma
vier preenchida, o comportamento muda depois da virada.

**Uma coluna com tipo diferente.** No banco limpo, `clustering_sync_version.version` é `bigint`;
no migrado, continua `integer`. A migration do APIP que faz essa troca se chama
`025_390_to_3100`, o mesmo nome de uma migration que o Enterprise 3.9 já tinha aplicado, e por
isso o APIP a considera executada. A tabela só é usada pela sincronização incremental do modo
híbrido. Em modo tradicional, como neste roteiro, fica vazia e a diferença não tem efeito.

**O registro de migrations.** O `schema_meta` guarda 26 subsistemas que o APIP não tem, 11 deles
`enterprise*`. E o subsistema `core` registra as migrations do Enterprise e do OSS para as
mesmas transições, com nomes diferentes: `014_230_to_260`, `015_260_to_270` e `016_270_to_280`
de um lado, `014_230_to_270` e `015_270_to_280` do outro.

Nada disso atrapalha o funcionamento: a configuração e os tokens se comportam no APIP como no
3.4, que é o que o teste da etapa 6 verifica. Mas o banco deixa de ser idêntico a uma instalação
OSS nova, e upgrades futuros do APIP vão rodar sobre esse schema misto. Apagar as sobras à mão
(`DROP TABLE`, `DROP COLUMN`) não é recomendado: exige conhecer as dependências entre elas e não
é suportado. Se um schema limpo for requisito, o caminho é recriar o banco (veja
[Alternativas](#alternativas-recriar-o-banco-com-o-deck)), ao custo dos tokens.

Nada disso é suportado pela Kong: a documentação dela cobre upgrades dentro da mesma edição, não
Enterprise → OSS. O que sustenta o caminho é o teste: configuração e tokens funcionando no APIP,
e o banco original intacto para o rollback.

## Por que passar pelo 3.9

O APIP também aceita a cópia do banco 3.4 diretamente: as migrations rodam e o gateway sobe. Mas
aí o APIP aplica as migrations do core OSS do 3.5 ao 3.9 sobre um schema Enterprise 3.4, e as
migrations Enterprise desse intervalo nunca rodam. O banco termina numa combinação que nenhum
produto gerou.

Passando pelo 3.9, cada edição faz a parte que conhece: o Enterprise sobe o próprio schema até
o 3.9, e o APIP, cujo core é o OSS 3.9, encontra um banco já na release dele e só acerta a
diferença de numeração entre as edições. Se algo der errado no ensaio, o banco intermediário
ainda é um Enterprise 3.9 válido.

## Alternativas: recriar o banco com o decK

Se o schema limpo importar mais do que os tokens, há o caminho de recriar: banco novo criado pelo
APIP e a configuração restaurada com `deck gateway sync` a partir do `kong-oss.yaml` da etapa 6.
Contra um APIP vazio:

```sh
deck gateway validate kong-oss.yaml --kong-addr <admin api do APIP novo>
deck gateway sync     kong-oss.yaml --kong-addr <admin api do APIP novo>   # Created: 6
```

O `validate` do dump original, sem limpeza, falha no plugin `oauth2`:

```pre
Error: validate entity 'plugins (oauth2)': HTTP status 400 (message: "3 schema violations
(config.persistent_refresh_token: unknown field; protocols.5: expected one of: grpc, grpcs,
http, https; protocols.6: expected one of: grpc, grpcs, http, https)")
```

Além desses dois, o `clean-enterprise.sh` remove `_workspace` e entidades Enterprise
(`consumer_groups`, `rbac_*`, `licenses`), que não aparecem num dump de free mode mas apareceriam
no de uma instalação licenciada.

A lista de regras do script cobre um dump de free mode, não o universo Enterprise. Para estender:
rode o `validate`, veja o que ele recusa, acrescente uma regra, rode de novo.

O custo é que **os tokens se perdem**: o decK não os exporta, e todos os clientes precisam pedir
tokens novos. Dá para reimportá-los pela Admin API (`POST /oauth2_tokens`, a partir de um dump com
`--with-id`, para que credenciais e services mantenham os ids), mas são milhões de chamadas, uma
por token. Com o volume de produção, o caminho deste roteiro preserva os tokens sem movê-los.

## A mesma coisa em Kubernetes

O [VKDR.md](VKDR.md) mostra o destino em um cluster k3d com a CLI do `vkdr`: Kong em modo
standard com a imagem distroless do APIP e a configuração restaurada pelo decK. Lá aparecem dois
problemas que o docker compose não tem: os init containers do chart oficial não rodam em imagem
sem shell, e o Ingress Controller disputa o banco com o decK.

## Limpeza

```sh
docker compose --profile green down -v
rm -f kong.yaml kong-oss.yaml token-*.json
```
