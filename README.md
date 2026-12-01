# Observatório de Preços de Combustíveis

[![CI/CD](https://github.com/Leandrodasilvahuber/observatorio-combustiveis/actions/workflows/ci.yml/badge.svg)](https://github.com/Leandrodasilvahuber/observatorio-combustiveis/actions/workflows/ci.yml)

Pipeline de dados que coleta os preços de combustíveis da ANP (Levantamento de
Preços de Combustíveis), organiza em camadas (bronze, raw, staging, marts) e
publica a cada 30 dias um mapa do Brasil com o ranking de preço por estado.

**No ar:** <https://www.leandrohuber.freeddns.org/gasolina>

![Mapa do Brasil com o preço médio da gasolina por estado, refinarias, portos, ferrovias e a lista de estados com bandeiras](docs/mapa.png)

A ideia central é **pagar só pelo que roda**: a página fica sempre no ar
(Lambda + CloudFront, centavos por mês), enquanto o pipeline pesado (Postgres,
Airflow e dbt) sobe a cada 30 dias na EC2 que já hospeda os outros sites, roda
uma vez e para os contêineres. Não há máquina própria do projeto. Tudo é
desenvolvido localmente com LocalStack, e o mesmo Terraform sobe para a AWS.

## Sumário

- [Arquitetura](#arquitetura)
- [Ciclo de 30 dias na AWS](#ciclo-de-30-dias-na-aws)
- [Pipeline de dados](#pipeline-de-dados)
- [O site (/gasolina)](#o-site-gasolina)
- [CI/CD](#cicd)
- [Segurança](#segurança)
- [Custos](#custos)
- [Ambiente local](#ambiente-local)
- [Qualidade: análise estática e testes](#qualidade-análise-estática-e-testes)
- [Estrutura](#estrutura)
- [Detalhes do pipeline](#detalhes-do-pipeline)
- [API](#api)
- [Deploy na AWS](#deploy-na-aws)
- [Operação](#operação)
- [Sobre este repositório](#sobre-este-repositório)

## Arquitetura

```mermaid
flowchart LR
    ANP[("ANP<br/>dados abertos<br/>CSV 4 semanas")]
    IBGE[("IBGE<br/>malha das UFs")]

    subgraph AWS["AWS (us-east-1)"]
        direction LR
        SCH["EventBridge Scheduler<br/>rate(30 days)"]

        subgraph EC2["EC2 compartilhada huber (t3.small, sempre ligada)"]
            direction TB
            AF["Airflow<br/>DAG observatorio_combustiveis"]
            PG[("Postgres<br/>raw · staging · marts")]
            DBT["dbt<br/>modelos + testes"]
            AF --> DBT --> PG
            AF --> PG
        end

        subgraph S3["S3 observatorio-dev-ACCOUNT"]
            BR["bronze/anp/..."]
            RES["resultados/*.json"]
            DEP["deploy/observatorio.tar.gz"]
            LOGS["logs/"]
        end

        LBD["Lambda observatorio-dev-api<br/>Function URL (AWS_IAM)"]
        CF["CloudFront<br/>www.leandrohuber.freeddns.org"]
        SSM[("SSM<br/>/observatorio/dev/api-origem")]
        DOC["Documento SSM<br/>observatorio-dev-ciclo"]
    end

    V(("Visitante"))
    GH["GitHub Actions<br/>CI/CD"]

    SCH -- "ssm:SendCommand" --> DOC
    DOC -- "roda o ciclo" --> EC2
    ANP -- "download" --> AF
    AF -- "CSV original" --> BR
    AF -- "resumo do período" --> RES
    EC2 -- "logs do ciclo" --> LOGS
    DEP -- "código a cada ciclo" --> EC2
    RES -- "s3:GetObject" --> LBD
    LBD -- "OAC (assinado)" --- CF
    CF -- "/gasolina" --> V
    IBGE -. "scripts/gerar_mapa.py<br/>(uma vez)" .-> LBD
    GH -- "terraform apply (OIDC)" --> AWS
    LBD -. "domínio" .-> SSM
    SSM -. "lido pelo stack do site" .-> CF
```

Quatro decisões explicam o desenho:

| Decisão | Por quê |
|---|---|
| **Contêineres na EC2 que já existe** em vez de RDS/MWAA ou EC2 própria | Postgres e Airflow gerenciados custariam dezenas de dólares por mês para rodar 30 min a cada 30 dias. Na EC2 compartilhada dos sites, o ciclo só ocupa memória enquanto roda, e o Postgres fica num volume Docker do disco dela. |
| **A Lambda nunca consulta o banco** | O banco fica desligado quase o tempo todo. O pipeline publica JSON prontos no S3 e a Lambda só lê. |
| **dbt dentro do Postgres** | As transformações e os testes de qualidade ficam versionados em SQL. Quem grava no S3 é a task `publicar_resultados`. |
| **Página sem dependências externas** | Mapa (SVG), CSS, JS e bandeiras saem da própria Lambda: nada de CDN, e funciona com a CSP rígida do site. |

## Ciclo de 30 dias na AWS

```mermaid
sequenceDiagram
    autonumber
    participant SCH as EventBridge Scheduler
    participant EC2 as huber (documento SSM)
    participant S3 as S3
    participant AF as Airflow + Postgres
    participant ANP as ANP

    SCH->>EC2: SendCommand observatorio-dev-ciclo (a cada 30 dias)
    EC2->>S3: modo manutenção? (config/MANUTENCAO)
    EC2->>S3: baixa deploy/observatorio.tar.gz
    EC2->>AF: docker compose up (Postgres + Airflow)
    EC2->>AF: encerra execuções presas de um ciclo anterior
    EC2->>AF: dispara a DAG e espera (até 3 h)
    AF->>ANP: baixa as últimas 4 semanas
    AF->>S3: bronze/anp/execucao=DATA/*.csv
    AF->>AF: validar → carregar_raw → dbt build
    AF->>S3: resultados/AAAA-MM-DD.json e depois latest.json
    EC2->>S3: logs/ciclo-*.log e airflow-*.tar.gz
    EC2->>AF: docker compose stop (Postgres fica no volume)
```

- **Primeira execução:** o documento (`infra/modules/runner/ciclo_host.sh.tftpl`)
  cria um swap de 2 GB, instala Compose e buildx e gera
  `/opt/observatorio/.env` com senhas aleatórias (não passam pelo Terraform
  nem pelo Git). Nas seguintes, só baixa o pacote e roda o ciclo.
- **Convivência com os sites:** a huber tem 2 GB. O Airflow roda enxuto (1
  worker no api-server, 2 tasks em paralelo) e com `mem_limit`/`cpus` no
  Compose: um excesso mata só o contêiner do pipeline, nunca a máquina.
- **Credenciais:** a huber assume o papel `observatorio-dev-host` (bucket do
  projeto) pelo arquivo `/opt/observatorio/aws-config`; a role compartilhada
  da máquina não ganha acesso ao bucket.
- **Cobertura:** a ANP publica as últimas 4 semanas (28 dias), então cerca
  de 2 dias entre um ciclo e outro ficam fora do histórico do `fct_precos`. O
  mapa usa só os 10 dias mais recentes de cada produto e não é afetado.
- **Atualizar o código:** cada deploy envia um novo pacote ao S3, e o próximo
  ciclo usa a versão nova.
- **Proteções:** qualquer falha no ciclo envia os logs e para os contêineres
  (a memória volta para os sites); o SSM encerra o comando após 4 h, e o
  SIGTERM ainda passa pelo finalizar.

## Pipeline de dados

```mermaid
flowchart LR
    subgraph DAG["DAG observatorio_combustiveis"]
        direction LR
        T1["baixar_para_bronze"] --> T2["validar"] --> T3["carregar_raw"] --> T4["dbt_build"] --> T5["publicar_resultados"]
    end

    T1 -. "CSV como veio" .-> B[("S3 bronze")]
    T2 -. "cabeçalho de cada CSV" .-> B
    T3 -. "COPY, tudo texto" .-> R[("raw.precos_anp")]
    T4 -. "tipos, dedup, agregados, testes" .-> M[("staging + marts")]
    T5 -. "lê os marts" .-> M
    T5 -. "JSON do período" .-> J[("S3 resultados/")]
```

Se qualquer task falhar, nada é publicado e o site segue servindo o último
período válido.

### Camadas

| Camada | Onde | Conteúdo |
|---|---|---|
| **bronze** | S3 `bronze/anp/execucao=DATA/` | CSV original da ANP, versionado pelo bucket |
| **raw** | Postgres `raw.precos_anp` | Valores exatamente como vieram, todos `text`, mais `arquivo_origem` e `carregado_em` |
| **staging** | `staging.stg_precos` (view) | Tipos, limpeza e uma linha por posto, produto e dia |
| **marts** | `marts.*` | Fato incremental e agregados do período |
| **resultados** | S3 `resultados/*.json` | Resumo do período servido pela Lambda |

### Linhagem do dbt

```mermaid
flowchart LR
    SRC[("raw.precos_anp")] --> STG["stg_precos<br/><i>view</i>"]
    STG --> FCT["fct_precos<br/><i>incremental (merge)</i>"]
    FCT --> UF["agg_uf_periodo<br/><i>tabela</i>"]
    FCT --> ETA["agg_etanol_compensa<br/><i>tabela</i>"]
    UF --> JSON["publicar_resultados<br/>→ resultados/*.json"]
    ETA --> JSON

    STG -. "not_null · preco_fora_da_faixa" .-> QA{{"testes"}}
    FCT -. "accepted_values · chave_unica_fct" .-> QA
    UF -. "not_null" .-> QA
```

## O site (/gasolina)

A Lambda fica atrás da CloudFront do domínio, ao lado de outros projetos que
**não mudam**. A distribuição pertence ao stack `distributed-ecommerce-system`
(repositório [lab_dist_system](https://github.com/Leandrodasilvahuber/lab_dist_system)),
que ganhou só uma origem e um behavior para `/gasolina*`.

```mermaid
flowchart LR
    V(("Visitante")) --> CF["CloudFront<br/>www.leandrohuber.freeddns.org"]
    CF -- "/ (padrão)" --> HELLO["Lambda hello world"]
    CF -- "/huberclaude*" --> HC["Lambda HüberClaude"]
    CF -- "/laboratory* · /dashboard/*" --> DASH[("S3 dashboard")]
    CF == "/gasolina*" ==> GAS["Lambda observatorio-dev-api<br/>(este repositório)"]
    GAS --> RES[("S3 resultados/")]

    style GAS fill:#2a78d6,color:#fff
```

| Detalhe | Como fica |
|---|---|
| Autenticação da origem | Function URL com `AWS_IAM`; só esta distribuição chama (OAC + duas permissões no Terraform deste repositório) |
| Cache | Política própria `dev-ecommerce-gasolina` (no template do site, `GasolinaCachePolicy`): respeita o `max-age=300` da Lambda e põe na chave só as query strings que a Lambda usa (`formato`, `periodo` e o `v` dos estáticos), então `?x=<aleatório>` não fura o cache. A gerenciada `UseOriginCacheControlHeaders-QueryStrings` não serve: inclui o `Host` na chave e o repassa à origem, e a Function URL responde 403 |
| CSP do site | `script-src 'self'; style-src 'self'`: por isso CSS e JS são arquivos (`/gasolina/estilo.css`, `/gasolina/mapa.js`), e só o bloco de dados `application/json` é inline |
| Cache de CSS/JS | Os links levam um hash do conteúdo (`?v=...`), então um deploy novo aparece sem invalidação |
| Ligação entre os stacks | O Terraform publica o domínio da Function URL em `/observatorio/dev/api-origem` (SSM), que o template do site lê a cada deploy |

### O mapa

- **Cor pelo preço:** uma escala contínua de um tom só (azul), igual para
  todos os produtos e estados, vai do preço médio mais barato ao mais caro do
  produto escolhido; a cor é proporcional ao valor (estados com preços
  próximos ficam com tons próximos). No tema claro, mais escuro é mais caro; no
  escuro a luminosidade se inverte, para o mais caro não sumir no fundo.
  Estados sem coletas ficam em cinza. Os tons (`--esc-0` a `--esc-3` em
  `api/estilo.css`) passaram no validador de paleta (um tom, luminosidade
  monotônica, ponta clara com contraste mínimo de 2:1 sobre o cartão).
- **Legenda:** o degradê da escala com um tique por estado na posição do preço
  dele e os preços das duas pontas; o estado em destaque no mapa ou na lista
  também se destaca na legenda.
- **Visual:** siglas dos estados grandes no mapa, sombra leve sob o país,
  contorno de destaque com halo (visível em qualquer tom da escala) e botões
  de produto neutros, para a escala ser a única cor de dado da página.
- **Dica de cada estado:** ao passar o mouse, tocar ou focar pelo teclado,
  aparecem bandeira, posição no ranking, preço médio, mínimo, máximo, coletas
  e a refinaria, o porto ou o polo de etanol mais perto (em linha reta, a
  partir do centro do estado). A lista ao lado destaca o mesmo estado.
- **Camadas por produto**, cada uma com um boneco próprio e liga/desliga no
  canto do mapa:

  | Produto | Camadas |
  |---|---|
  | Gasolina, aditivada, diesel, diesel S10 | 14 refinarias, 14 portos que recebem combustível importado, ferrovias de combustível (Paulínia → Rondonópolis e Itaqui → Porto Nacional) e a BR-174 (Manaus → Roraima) |
  | Etanol | 10 regiões com mais usinas |
  | GNV | gasoduto Bolívia–Brasil (Gasbol), com o gás animado correndo pelo cano |

  Ferrovias são desenhadas com trilhos e dormentes, e a rodovia com faixa
  central. As posições são aproximadas (pela cidade) e ficam em
  `api/instalacoes.json`; os pontos são projetados no mesmo sistema do mapa
  (`projecao` em `api/mapa_brasil.json`), e bonecos sobrepostos são afastados
  só na tela.
- **Layout:** no computador, mapa e ranking cabem numa tela, com os cards
  alinhados e a lista rolando por dentro. No celular, o mapa vem primeiro, a
  lista rola na própria caixa e os botões de produto rolam para o lado. Tema
  claro e escuro.
- **Contornos:** `api/mapa_brasil.json`, gerado por `scripts/gerar_mapa.py`
  a partir da malha oficial do IBGE (equiretangular, simplificada com
  Douglas-Peucker, 32 KB).
- **Bandeiras:** as 27 numa imagem só (`api/bandeiras.png`, 28 KB), gerada por
  `scripts/gerar_bandeiras.py` a partir do Wikimedia Commons e servida pela
  Lambda, já que a CSP não permite imagens de outros domínios.

## CI/CD

```mermaid
flowchart LR
    PUSH["push / pull request"] --> E["Análise estática<br/>ruff · shellcheck · actionlint<br/>dbt parse · terraform fmt/validate · tflint"]
    PUSH --> T["Testes unitários<br/>pytest"]
    E --> G{"push na prod?"}
    T --> G
    G -- "não" --> FIM(["fim"])
    G -- "sim" --> D["Deploy (ambiente producao)"]

    subgraph D_["job deploy"]
        direction TB
        O["OIDC: assume github-deploy-observatorio<br/>(sem chave guardada no GitHub)"] --> P["make pacote"]
        P --> I["terraform init (state no S3)"]
        I --> PL["terraform plan -out"]
        PL --> A["terraform apply"]
        A --> F["teste de fumaça em /gasolina"]
    end
    D --> O
```

- **Workflow único** (`.github/workflows/ci.yml`): análise estática e testes em
  todo push (`main` e `prod`) e pull request; o deploy só roda em push na
  `prod`, depois dos dois. A `main` é a branch de trabalho e só roda os testes;
  publicar é levar a `main` para a `prod` (`git push origin main:prod`).
- **Sem chaves de acesso:** o GitHub Actions assume o papel
  `github-deploy-observatorio` via OIDC. O papel só aceita o ambiente
  `producao` deste repositório, e o ambiente só aceita a branch `prod`. O
  GitHub identifica o repositório pelos IDs numéricos (subject imutável:
  `repo:Leandrodasilvahuber@45015902/observatorio-combustiveis@1429861598`),
  então recriar um repositório com o mesmo nome não herda o acesso.
- **Um apply por vez:** `concurrency: deploy-aws` enfileira deploys seguidos
  em vez de rodar dois no mesmo state.
- **Actions fixadas por SHA**, com a versão em comentário.
- **Ordem com o site:** na primeira vez, este repositório faz o deploy antes
  (cria a Lambda e o parâmetro SSM) e depois o `lab_dist_system` adiciona a
  rota. Depois disso os dois são independentes.

## Segurança

| Camada | Medida |
|---|---|
| Rede | Postgres sem porta no host; Airflow só em localhost da huber, acessado por túnel do Session Manager |
| EC2 | Máquina compartilhada com IMDSv2 obrigatório (hop limit 2); senhas geradas nela na primeira execução |
| IAM | Um papel por componente com privilégio mínimo: host (bucket do projeto, assumido pela role da huber, que só tem `sts:AssumeRole` nele), Lambda (lê só `resultados/`; `ListBucket` no bucket, que mostra os nomes das chaves, para distinguir 404 de erro de permissão), Scheduler (`ssm:SendCommand` só do documento do ciclo e só na huber) |
| Lambda | Function URL com `AWS_IAM`, chamada só pela CloudFront via OAC; o código só muda via Terraform |
| CI/CD | OIDC por ambiente; papel de deploy restrito a recursos `observatorio-dev-*`, sem poder alterar a si mesmo. Todo papel que ele cria ou altera carrega a política-limite `observatorio-dev-limite-papeis` (permissions boundary), que ele não consegue remover: nenhuma política inline vai além do bucket do projeto, logs e mandar o documento do ciclo para a huber. `PassRole` só para Lambda e Scheduler; o deploy não tem nenhuma permissão de EC2 |
| Página | CSP do site sem inline; dados escapados para não fechar o `<script>`; texto dos dados só por `textContent` |
| State | Bucket versionado, criptografado, sem acesso público, com lock nativo do S3 |
| Repositório | Sem IDs da conta no código: o bucket do state e a CloudFront chegam por `-backend-config` e variável do GitHub |

## Custos

Estimativa mensal em us-east-1, com um ciclo a cada 30 dias:

| Item | Uso | Custo aproximado |
|---|---|---|
| EC2 | nenhuma própria: roda na huber, que já fica ligada para os sites (t3.small, 16 GB) | rateado com os sites |
| SSM Run Command + Scheduler | 1 execução por mês | sem custo |
| S3 | poucos MB + requisições | < US$ 0,10 |
| Lambda + CloudFront | tráfego baixo, cache de 5 min | dentro do nível gratuito |
| **Total do projeto** | | **< US$ 0,10** |

**Teto da conta:** um orçamento de US$ 12/mês avisa por e-mail em 50%, 80% e
100% (e quando a previsão passa de 100%). Ao estourar, uma ação automática do
kill switch do site (stack `leandrohuber-site`) desliga os CloudFronts e para
as EC2, inclusive a huber, onde o ciclo roda.

## Ambiente local

```mermaid
flowchart LR
    subgraph DC["docker compose"]
        LS["LocalStack :4566<br/>S3 · Lambda · IAM · EC2 simulada"]
        PG[("Postgres :5432")]
        AF["Airflow :8080"]
        HOME["home (nginx) :8000"]
    end
    AF --> PG
    AF --> LS
    HOME -- "Host: observatorio.lambda-url..." --> LS
    DEV(("você")) --> HOME
    DEV --> AF
```

| Serviço | Porta (host) | Observação |
|---|---|---|
| LocalStack | 4566 | S3, Lambda e cia.; os dados somem ao reiniciar o contêiner |
| Postgres | 5432 (`POSTGRES_PORT`) | bancos `observatorio` (dados) e `airflow` (metadados) |
| Airflow | 8080 | modo standalone, sem login no ambiente local |
| Home | 8000 (`HOME_PORT`) | nginx que repassa para a Lambda: o mapa em <http://localhost:8000> |

```bash
make up            # cria o .env, sobe os serviços e aplica o Terraform no LocalStack
make dag-test      # executa a DAG uma vez, em primeiro plano
make bronze-ls     # arquivos no bronze
make raw-stats     # linhas por arquivo na raw
make dbt-build     # roda só o dbt (modelos + testes)
make marts-stats   # linhas em cada camada
make resultados-ls # JSON publicados
make api-url       # URL da Lambda local
make api-test      # chama a API local
make psql          # consulta o banco
make test          # testes unitários
make lint          # análise estática
make down          # para tudo (Postgres mantém os dados)
make reset         # para tudo e apaga os volumes
```

Para imitar a AWS (rodar uma vez e derrubar): `make dag-test` e depois
`docker compose stop airflow postgres`; o LocalStack e a home continuam no ar.
`make dag-run` despausa a DAG, que passa a rodar sozinha a cada 30 dias.

Revise as senhas no `.env` (criado a partir do `.env.example`) antes da
primeira subida; elas só são aplicadas quando o volume do Postgres é criado.

### Diferenças em relação à AWS

- `make infra-local` copia `infra/localstack/localstack_override.tf` (provider
  apontando para o LocalStack, state local) e `localstack.auto.tfvars` (Lambda
  na raiz, URL pública, sem CloudFront). Os alvos `*-aws` apagam esses arquivos.
- A Function URL local tem ID fixo (tag `_custom_id_`, `API_URL_ID_LOCAL` no
  `.env`): `http://observatorio.lambda-url.us-east-1.localhost.localstack.cloud:4566/`.
- O nginx da home remove `Referer` e `Origin`: a checagem de CORS do LocalStack
  recusa (403) os arquivos da página quando eles vêm de outra origem.
- O LocalStack gratuito cria as permissões IAM mas não as aplica
  (`ENFORCE_IAM` é pago): uma permissão faltando só aparece na AWS. O
  documento SSM do ciclo é criado mas não executa (a "huber" local é só um ID).
- O LocalStack 4.14.0 roda sem conta; as versões `2026.x` exigem
  `LOCALSTACK_AUTH_TOKEN` e `LOCALSTACK_VERSION` no `.env`.

## Qualidade: análise estática e testes

| Ferramenta | O que verifica | Configuração |
|---|---|---|
| ruff | lint (pycodestyle, pyflakes, bugbear, pyupgrade), imports, segurança (bandit) e formatação | `ruff.toml` |
| shellcheck | scripts do ciclo, do Postgres e o do documento SSM | `make lint` |
| actionlint | sintaxe e expressões do workflow (com shellcheck nos `run:`) | CI |
| dbt parse | modelos, `ref()`, sources e YAMLs, sem conectar no banco | CI |
| terraform fmt / validate | formatação e validação das raízes `infra/bootstrap` e `infra/envs/dev` | `make lint` |
| tflint | boas práticas do Terraform e regras da AWS (tipos de instância, argumentos inválidos) | `.tflint.hcl` |
| pytest | layout da ANP, carga raw, publicação, API (rotas, prefixo, CSP, erros, escape) | `tests/` |
| testes do dbt | qualidade dos dados a cada execução (ver [dbt](#dbt)) | `dbt/` |

`make lint` e `make test` rodam o mesmo que o CI (o tflint precisa estar
instalado).

## Estrutura

```
.github/workflows/ci.yml           CI/CD: análise estática, testes e deploy
docker-compose.yml                 LocalStack, Postgres, Airflow e home (local)
docker-compose.aws.yml             Postgres + Airflow na huber (sem LocalStack)
airflow/                           Imagem do Airflow (dbt em venv próprio)
dags/observatorio_combustiveis.py  DAG (só orquestração)
dags/observatorio/                 Lógica do pipeline, sem dependência do Airflow
  layout.py                        Colunas da ANP -> colunas do projeto (APELIDOS)
  bronze.py                        Tasks baixar_para_bronze e validar
  raw.py                           Task carregar_raw (COPY)
  publicar.py                      Task publicar_resultados (marts -> JSON no S3)
  sql/raw_precos_anp.sql           DDL do schema raw
dbt/                               Projeto dbt (models, testes singulares, profiles)
api/handler.py                     Lambda: rotas, JSON, mapa e arquivos da página
api/pagina.html                    Página do mapa (dados entram no lugar de __DADOS__)
api/estilo.css, api/mapa.js        CSS e JS da página (servidos pela Lambda)
api/mapa_brasil.json               Contornos das UFs em SVG e a projeção usada nos pontos
api/instalacoes.json               Refinarias, portos, polos de etanol e rotas (lat/lon)
api/bandeiras.png                  Bandeiras das 27 UFs numa imagem só
scripts/gerar_mapa.py              Regera o mapa_brasil.json a partir do IBGE
scripts/gerar_bandeiras.py         Regera o bandeiras.png a partir do Wikimedia Commons
ec2/ciclo.sh                       Ciclo na huber: sobe, roda a DAG, envia logs, para
ec2/encerrar_execucoes_pendentes.py  Encerra execuções presas antes do disparo
postgres/init/                     Cria o banco do Airflow na primeira subida
tests/                             Testes unitários
infra/bootstrap                    Bucket do state e papel do GitHub Actions (uma vez)
infra/modules/storage              Bucket do projeto
infra/modules/api                  Lambda, Function URL, permissões da CloudFront, SSM
infra/modules/runner               Papel host, documento SSM do ciclo e Scheduler
infra/envs/dev                     Ambiente dev (igual para LocalStack e AWS)
infra/localstack                   Overrides do ambiente local e template do nginx
docs/                              Imagens do README
```

## Detalhes do pipeline

### Camada raw

`raw.precos_anp` guarda os valores exatamente como vieram da ANP, todos como
`text` (CNPJ com pontuação, preço com vírgula, data em DD/MM/AAAA), mais
`arquivo_origem` (chave no bronze) e `carregado_em`. Conversões, limpeza e
deduplicação ficam na staging (dbt).

- **Colunas pelo nome:** o cabeçalho é normalizado (sem acentos, BOM e
  espaços) e mapeado por `APELIDOS` em `layout.py`. Reordenar colunas não
  quebra a carga; se a ANP renomear uma, `validar` falha listando a ausente.
- **Idempotência:** a carga apaga as linhas do mesmo `arquivo_origem` e
  insere de novo na mesma transação. Reexecutar não duplica.
- **Sobreposição:** cada execução baixa as últimas 4 semanas, então a mesma
  coleta aparece em execuções diferentes. A deduplicação é feita na staging.
- **URLs:** padrão em `config.py`; para trocar sem alterar código, crie a
  Variable `anp_urls` no Airflow com uma lista JSON de URLs.

Na raw, campos vazios ficam como `''` (texto como veio); a staging os
converte em nulos. Linhas com número de colunas diferente do cabeçalho são
carregadas e contadas em um aviso no log da task `carregar_raw`. Duas execuções
no mesmo dia gravam a mesma chave no bronze; o versionamento do bucket preserva
o arquivo anterior.

### dbt

| Modelo | Tipo | Conteúdo |
|---|---|---|
| `staging.stg_precos` | view | CNPJ só com dígitos, `numeric(10,3)`, `date`, municípios em maiúsculas, bandeira vazia vira `SEM BANDEIRA`; uma linha por posto, produto e dia (fica a carga mais recente) |
| `marts.fct_precos` | incremental (merge) | Reprocessa os últimos 35 dias e faz upsert por `cnpj, produto, data_coleta` |
| `marts.agg_uf_periodo` | tabela | Média, mínimo, máximo e coletas por UF e produto nos 10 dias mais recentes de cada produto |
| `marts.agg_etanol_compensa` | tabela | Gasolina comum x etanol por município; `etanol_compensa` se a razão for ≤ 0,70 |

Testes:

- **Na staging** (rodam antes do fato incremental, então uma linha ruim para o
  build sem entrar nele): `not_null` em CNPJ, produto, UF, data e preço, e
  `preco_fora_da_faixa` (0 a 20). Data ou preço fora do formato viram nulos e
  reprovam o `not_null`, em vez de derrubar a view com erro de conversão.
- **No fato:** `not_null`, `accepted_values` (27 UFs, 6 produtos) e
  `chave_unica_fct`.
- **Nos agregados:** `not_null`.

As linhas reprovadas ficam em `dbt_falhas.<teste>` para consulta. Corrigida a
raw, o próximo build passa normalmente. Para reprocessar tudo:
`docker compose exec airflow /opt/dbt/bin/dbt build --full-refresh --project-dir /opt/airflow/dbt --profiles-dir /opt/airflow/dbt`.
Atenção: a raw guarda só 45 dias de cargas, então o `--full-refresh` refaz o
`fct_precos` só com esse período e o histórico anterior se perde.

## API

Na AWS as rotas ficam sob `/gasolina` (variável `BASE_PATH` da Lambda);
localmente, na raiz.

| Requisição | Resposta |
|---|---|
| `GET /gasolina` | Mapa do último período |
| `GET /gasolina?formato=json` | JSON do último período (`resultados/latest.json`) |
| `GET /gasolina?periodo=AAAA-MM-DD` | Período que termina nessa data (mapa, ou JSON com `formato=json`) |
| `GET /gasolina/estilo.css`, `/gasolina/mapa.js`, `/gasolina/base.js`, `/gasolina/bandeiras.png` | Arquivos da página; `base.js` leva os contornos das UFs e as instalações (o PNG vai em base64, `isBase64Encoded`) |
| período em formato inválido | 400 (página HTML no mapa, JSON com `formato=json`) |
| período inexistente | 404 (idem; antes do primeiro ciclo a página avisa que ainda não há período publicado) |
| outro caminho / método | 404 / 405 |

As respostas têm `Cache-Control: max-age=300` e CORS aberto; os estáticos
pedidos com o `?v=` do conteúdo atual saem com cache de um ano (`immutable`).
A Lambda só lê `resultados/` e tem `ListBucket` para que um período
inexistente chegue como `NoSuchKey` (404); `AccessDenied` sobe como erro da
Lambda (502 na Function URL), e o teste
de fumaça do deploy falha. A conta tem cota de 10
execuções concorrentes, que não permite reservar concorrência
(`api_reserved_concurrency = -1`); o cache da CloudFront segura o volume.

O JSON publicado:

```json
{
  "periodo": {"inicio": "2026-10-08", "fim": "2026-10-17", "dias": 10},
  "periodo_por_produto": {"DIESEL": {"inicio": "2026-10-08", "fim": "2026-10-17"}, "...": {}},
  "gerado_em": "2026-10-22T13:48:30+00:00",
  "preco_medio_por_uf": [
    {"uf": "SP", "produto": "GASOLINA", "unidade": "R$ / litro",
     "preco_medio": 6.391, "preco_min": 5.39, "preco_max": 8.49, "coletas": 1462}
  ],
  "etanol_vs_gasolina": {
    "municipios_analisados": 399,
    "municipios_onde_etanol_compensa": 239,
    "melhores_para_etanol": [
      {"uf": "SP", "municipio": "ADAMANTINA", "gasolina": 6.363, "etanol": 3.449,
       "razao": 0.542, "etanol_compensa": true}
    ]
  }
}
```

`publicar_resultados` grava primeiro `resultados/<fim>.json` e só depois o
`latest.json`, para o `latest` nunca apontar para um período inexistente. A
janela mudou de 16 para 10 dias em outubro de 2026; arquivos antigos não têm
`dias` e cobrem 16.

## Deploy na AWS

### Primeira vez

```mermaid
flowchart TB
    B["1. Bootstrap (local, credencial admin)<br/>bucket do state + papel OIDC"] --> GH["2. GitHub: variável AWS_DEPLOY_ROLE_ARN,<br/>SITE_URL e ambiente producao (só prod)"]
    GH --> P["3. push na prod<br/>CI → terraform apply"]
    P --> E["4. make aws-ciclo: a huber<br/>roda o ciclo e publica"]
    P --> L["5. lab_dist_system: push em prod<br/>CloudFront ganha /gasolina*"]
    E --> OK(["/gasolina no ar"])
    L --> OK
```

1. **Bootstrap** (uma vez, com credencial administrativa):

   ```bash
   # O backend aponta para o bucket que este passo cria: a 1ª vez sobe com
   # state local (override temporário) e depois migra para o bucket.
   printf 'terraform {\n  backend "local" {}\n}\n' > infra/bootstrap/backend_override.tf
   terraform -chdir=infra/bootstrap init
   terraform -chdir=infra/bootstrap apply
   rm infra/bootstrap/backend_override.tf
   terraform -chdir=infra/bootstrap init -migrate-state \
     -backend-config="bucket=observatorio-tfstate-$(aws sts get-caller-identity --query Account --output text)"
   terraform -chdir=infra/bootstrap output deploy_role_arn
   ```

2. **GitHub:** variáveis do repositório `AWS_DEPLOY_ROLE_ARN` (output acima),
   `CLOUDFRONT_DISTRIBUTION_ARN` (CloudFront do site) e `SITE_URL`
   (`https://www.leandrohuber.freeddns.org`), e o ambiente
   `producao` restrito à branch `prod`.
3. **Push na `prod`:** o CI roda a análise estática e os testes e depois o
   `terraform apply`. Uma vez, com credencial administrativa, a role da huber
   ganha permissão de assumir o papel do pipeline (fica fora deste projeto,
   que não altera a role compartilhada):

   ```bash
   aws iam put-role-policy --role-name huber-teacher-ec2 --policy-name huber-observatorio-assume \
     --policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"sts:AssumeRole","Resource":"arn:aws:iam::ACCOUNT:role/observatorio-dev-host"}]}'
   ```

   Depois, `make aws-ciclo` roda o primeiro ciclo (cerca de 10 min, com a
   instalação e o build do Airflow).
4. **Rota no site:** push em `prod` no `lab_dist_system`, que lê o parâmetro
   SSM e adiciona `/gasolina*` à CloudFront.

Atenção: no dev o
bucket tem `force_destroy`, então `make destroy-aws` apaga também o bronze e o
histórico de resultados.

### Depois

Qualquer push na `prod` faz o deploy; na `main`, só os testes. Pela máquina local também funciona
(`make plan-aws` / `make deploy-aws`, com `AWS_PROFILE` no `.env`), usando o
mesmo state no S3.

## Operação

| Situação | O que fazer |
|---|---|
| Rodar fora da agenda | `make aws-ciclo` (roda um ciclo e para os contêineres) |
| Ver o último ciclo | `make aws-ultimo-log`; logs das tasks em `logs/airflow-*.tar.gz` |
| Execução falhou | `make aws-manutencao`; na huber (`make aws-shell`), subir com `docker compose up -d` em `/opt/observatorio/app`; `make aws-tunel` (Airflow em localhost:8080), corrigir, reexecutar a DAG, parar com `docker compose stop` e `make aws-fim-manutencao` |
| ANP mudou as URLs | Variable `anp_urls` no Airflow (lista JSON), sem alterar código |
| ANP mudou o layout | A task `validar` lista as colunas ausentes; ajustar `APELIDOS` em `layout.py` |
| Teste do dbt reprovado | Linhas em `dbt_falhas.<teste>`; o site segue com o último período bom |
| Reprocessar tudo | `dbt build --full-refresh` dentro do contêiner do Airflow (perde o histórico do fato com mais de 45 dias, que já saiu da raw) |
| Mexer na huber | A máquina é dos sites (repositório teacher); se precisar parar e ligar, o IP muda e o `deploy/aws-setup.sh --cloudfront-only` do teacher reaponta o CloudFront |
| Regerar o mapa | `python scripts/gerar_mapa.py` (só se mudar a malha ou a simplificação) |
| Regerar as bandeiras | `python scripts/gerar_bandeiras.py` (precisa do Pillow) |
| Incluir refinaria, porto ou rota | Editar `api/instalacoes.json` (lat/lon; rotas são listas de `[lon, lat]`) |

O modo manutenção pode ser ativado pelo arquivo `/opt/observatorio/MANUTENCAO`
na huber ou pelo objeto `s3://BUCKET/config/MANUTENCAO` (o
`make aws-manutencao` usa este). Com ele ativo, o ciclo não roda e não para
os contêineres que estiverem no ar.

## Sobre este repositório

Projeto de portfólio: o código está aberto para leitura e download, mas o
repositório não recebe issues, pull requests nem comentários. Nenhuma
credencial fica no código: senhas são geradas na huber, o deploy usa OIDC e os
IDs da conta chegam por configuração.
