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

O banco reaproveitado funciona, mas fica com tabelas e colunas Enterprise sem uso. Quem precisa
de um schema idêntico ao de uma instalação OSS nova tem uma
[variante](#variante-banco-limpo-com-os-tokens-copiados-por-sql): banco criado pelo APIP,
configuração restaurada pelo decK e tokens copiados por SQL. As duas foram testadas com 5 milhões
de tokens.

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
- [Variante: banco limpo, com os tokens copiados por SQL](#variante-banco-limpo-com-os-tokens-copiados-por-sql)
  - [Banco novo e configuração](#banco-novo-e-configuração)
  - [Carga dos tokens](#carga-dos-tokens)
  - [Sincronização final: o intervalo deixa de custar tokens](#sincronização-final-o-intervalo-deixa-de-custar-tokens)
  - [O banco ficou idêntico?](#o-banco-ficou-idêntico)
  - [Os dois caminhos lado a lado](#os-dois-caminhos-lado-a-lado)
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
mas sem nenhum token. A [variante](#variante-banco-limpo-com-os-tokens-copiados-por-sql) resolve
isso copiando os tokens por SQL.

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
OSS nova, e upgrades futuros do APIP vão rodar sobre esse schema misto. O próximo upgrade
pode tropeçar no mesmo problema de nomes que deixou `clustering_sync_version.version` com o tipo
errado.

Apagar as sobras com um script de `DROP TABLE` e `DROP COLUMN` não resolve isso de forma
confiável. As sobras têm dependências reais: 35 chaves estrangeiras ligam tabelas Enterprise a
tabelas comuns, e triggers das tabelas Enterprise gravam na tabela comum `tags`. Mas o problema
maior é o registro de migrations: para o banco ficar idêntico, o `schema_meta` teria de ser
reescrito à mão, e é ele que decide o que os upgrades futuros executam. Um script desses também
só vale para o par de versões e para o banco em que foi escrito.

Se o schema idêntico for requisito, a [variante](#variante-banco-limpo-com-os-tokens-copiados-por-sql)
chega lá por outro lado: monta um banco novo e traz os tokens para ele, sem apagar nada.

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

## Variante: banco limpo, com os tokens copiados por SQL

O caminho principal reaproveita o banco, e o banco fica com o schema misto descrito acima. Esta
variante chega a um banco **idêntico ao de uma instalação OSS nova**, sem perder os tokens. Em
vez de limpar o banco migrado, ela monta um banco novo e traz para ele só o que interessa:

1. o APIP cria o schema, com `kong migrations bootstrap`;
2. o decK restaura a configuração, a partir de um dump **com ids**;
3. o `copiar-tokens.sh` copia a tabela `oauth2_tokens` por SQL.

As etapas 3 a 5 do caminho principal (cópia do banco, migrations do 3.9 e downgrade) saem do
roteiro. O 3.9 não é usado.

A cópia dos tokens funciona porque a tabela `oauth2_tokens` tem exatamente as mesmas colunas no
Kong EE 3.4 e no APIP. Duas coisas precisam bater entre os bancos:

- **os ids** do service e da credencial OAuth de cada token, porque o token aponta para eles por
  chave estrangeira. É o `--with-id` do dump que faz o banco novo nascer com os mesmos ids;
- **o `ws_id`**, o id do workspace `default`, que é gerado na criação de cada banco e por isso
  difere. O script troca o da origem pelo do destino durante a cópia.

### Banco novo e configuração

Partindo do blue no ar, como no fim da [etapa 2](#etapa-2-pré-checagens-e-backup):

```sh
deck gateway dump --kong-addr http://localhost:8001 --with-id -o kong-ids.yaml
./clean-enterprise.sh kong-ids.yaml > kong-oss-ids.yaml

docker compose exec -T kong-db createdb -U kong kong_novo
docker compose run --rm apip-cli kong migrations bootstrap
docker compose --profile green up -d apip

deck gateway validate kong-oss-ids.yaml --kong-addr http://localhost:9001
deck gateway sync     kong-oss-ids.yaml --kong-addr http://localhost:9001   # Created: 6
```

O `clean-enterprise.sh` tira do dump o que o OSS recusa. O `validate` do dump original, sem
limpeza, falha no plugin `oauth2`:

```pre
Error: validate entity 'plugins (oauth2)': HTTP status 400 (message: "3 schema violations
(config.persistent_refresh_token: unknown field; protocols.5: expected one of: grpc, grpcs,
http, https; protocols.6: expected one of: grpc, grpcs, http, https)")
```

Além desses dois, o script remove `_workspace` e entidades Enterprise (`consumer_groups`,
`rbac_*`, `licenses`), que não aparecem num dump de free mode mas apareceriam no de uma
instalação licenciada. A lista cobre um dump de free mode, não o universo Enterprise. Para
estender: rode o `validate`, veja o que ele recusa, acrescente uma regra, rode de novo.

Como o dump já sai limpo, os plugins nascem sem `ws`/`wss` e sem `persistent_refresh_token`: o
`corrigir-protocolos.sh` não é necessário aqui.

### Carga dos tokens

```sh
./copiar-tokens.sh
```

```pre
1. inserindo os tokens que faltam no destino
inseridos: 4998661
2. apagando do destino os tokens que nao existem mais na origem
apagados: 1453
tokens no destino: 4997208
```

Com 5 milhões de tokens (2,3 GB), a carga inicial levou **6 min 27 s** neste laboratório, com os
dois databases no mesmo Postgres local. Entre instâncias diferentes, conte também com a rede.

Os números não fecham com os 5 milhões gerados, e é esperado. O passo 1 deixa de fora as linhas
que já venceram na origem. O passo 2 apaga as que venceram enquanto o passo 1 rodava: os tokens
sintéticos têm `created_at` espalhado pelos últimos 14 dias, então alguns atingem o `ttl` a cada
minuto. Em produção acontece o mesmo.

O script **sincroniza** os dois bancos, e pode rodar quantas vezes for preciso antes da virada:
insere no destino os tokens que faltam e apaga os que não existem mais na origem. Linhas já
vencidas na origem (`ttl` no passado) ficam de fora, porque o Kong não as enxerga. Cada um dos
dois passos roda numa transação.

As conexões vêm das variáveis `PSQL_ORIGEM` e `PSQL_DESTINO`, cada uma com o comando `psql`
completo; os padrões apontam para os dois databases deste compose. Em produção, com os bancos em
instâncias diferentes:

```sh
PSQL_ORIGEM="psql postgres://kong@banco-atual/kong" \
PSQL_DESTINO="psql postgres://kong@banco-novo/kong" ./copiar-tokens.sh
```

O script só lê da origem.

### Sincronização final: o intervalo deixa de custar tokens

No caminho principal, tudo o que acontece no 3.4 depois da cópia se perde: tokens emitidos nesse
intervalo somem, e tokens revogados voltam a valer. Aqui, basta rodar o script de novo
imediatamente antes de virar o tráfego. Emita um token no 3.4 e revogue outro, como na
[etapa 3](#etapa-3-cópia-do-banco), e sincronize:

```sh
./copiar-tokens.sh
```

```pre
1. inserindo os tokens que faltam no destino
inseridos: 3
2. apagando do destino os tokens que nao existem mais na origem
apagados: 229
tokens no destino: 4996974
```

Entre os inseridos está o token emitido no intervalo; entre os apagados, o revogado, os que
venceram desde a carga inicial e os que o green emitiu nos testes. A sincronização final levou
**54 s**: os 5 milhões de linhas passam de novo pelo script, mas quase nada é gravado.

**Depois da sincronização final, limpe o cache de cada nó do APIP.** O plugin `oauth2` guarda
em cache os tokens já consultados, inclusive os que não encontrou, e uma alteração feita por SQL
não avisa o gateway. Sem a limpeza, o token revogado continuaria valendo e o novo continuaria
recusado até o nó reiniciar. A Admin API limpa o cache de um nó; com vários nós, chame cada um
(ou reinicie os nós, que também limpa):

```sh
curl -s -o /dev/null -w "%{http_code}\n" -X DELETE localhost:9001/cache   # 204
```

Agora o green se comporta como o blue, inclusive no intervalo:

```sh
rm -f token-pw-green.json
./validar-oauth.sh green sincronizado
```

O `rm` descarta o par renovado num teste anterior no green: a sincronização apaga tudo o que o
green emitiu, porque não existe na origem. Pelo mesmo motivo, **nunca rode o `copiar-tokens.sh`
depois da virada**: ele apagaria os tokens emitidos pelo APIP.

Com a sincronização final, o que ainda se perde é só o que o 3.4 emitir ou revogar durante a
execução final do script e até a troca do tráfego: cerca de um minuto, neste laboratório.

### O banco ficou idêntico?

Compare o banco com um criado do zero pelo APIP, agora em tudo o que o schema tem: tabelas,
colunas (com tipo, default e nulidade), índices, constraints, triggers, funções e o registro de
migrations.

```sh
docker compose exec -T kong-db createdb -U kong kong_limpo
docker compose run --rm -e KONG_PG_DATABASE=kong_limpo apip-cli kong migrations bootstrap
./comparar-schema.sh kong_novo kong_limpo
```

```pre
tabelas        0
colunas        0
indices        0
constraints    0
triggers       0
funcoes        0
migrations     0
nenhuma diferenca
```

Nenhuma diferença: os dois bancos só diferem nos dados. Como controle, o mesmo script contra o
banco original do 3.4 aponta 54 tabelas, 372 colunas e 30 subsistemas de migrations diferentes.

### Os dois caminhos lado a lado

| | Reaproveitar o banco | Banco limpo + tokens por SQL |
| --- | --- | --- |
| Schema final | misto: 56 tabelas e 5 colunas Enterprise, uma coluna com tipo errado | idêntico ao de um OSS novo |
| Etapa intermediária com o EE 3.9 | sim | não |
| Configuração | vem junto com o banco | restaurada pelo decK, com o dump limpo |
| Ajuste dos protocolos `ws`/`wss` | `corrigir-protocolos.sh` depois da migração | já sai limpo do dump |
| Tokens | ficam na tabela, sem cópia | copiados por SQL (6 min 27 s para 5 milhões) |
| Intervalo entre cópia e virada | tokens emitidos se perdem, revogados voltam a valer | fechado pela sincronização final |
| Passo que exige cuidado | nenhum além do teste | limpar o cache do APIP depois da sincronização final |

## A mesma coisa em Kubernetes

O [VKDR.md](VKDR.md) mostra o destino em um cluster k3d com a CLI do `vkdr`: Kong em modo
standard com a imagem distroless do APIP e a configuração restaurada pelo decK. Lá aparecem dois
problemas que o docker compose não tem: os init containers do chart oficial não rodam em imagem
sem shell, e o Ingress Controller disputa o banco com o decK.

## Limpeza

```sh
docker compose --profile green down -v
rm -f kong.yaml kong-oss.yaml kong-ids.yaml kong-oss-ids.yaml token-*.json
```
