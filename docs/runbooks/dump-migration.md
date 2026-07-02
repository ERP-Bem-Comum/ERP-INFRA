# Runbook — Dump Migration (legado → core-api)

> **Status:** 🟢 GUIA DE REFERÊNCIA (reprodutível por qualquer pessoa).
> **Objetivo:** migrar um **dump do banco legado** (ERP financeiro antigo, MySQL/Cloud SQL, TypeORM,
> PK `int`) para o banco **`core`** do `core-api` (MySQL 8.4/Drizzle, DDD, PK UUID), de forma
> **segura, idempotente e auditável**.
>
> **A regra de ouro deste ETL:** nenhum dado entra no banco novo por `INSERT` direto. **Cada linha do
> legado é reconstruída passando pelos construtores de domínio do core-api.** Se a linha fere uma regra
> de negócio (CNPJ inválido, dinheiro que estoura, enum fora do catálogo, campo obrigatório vazio…), o
> **domínio recusa** e a linha vai para **quarentena** — nunca para o banco. O destino só recebe o que o
> domínio **provou ser válido**.
>
> Público-alvo: qualquer pessoa de Infra/Dev que precise rodar ou entender a migração. Não pressupõe
> conhecimento prévio do código.

---

## Índice

1. [Visão geral em 1 minuto](#1-visão-geral-em-1-minuto)
2. [Como o script funciona por dentro](#2-como-o-script-funciona-por-dentro)
3. [Pré-requisitos](#3-pré-requisitos)
4. [Passo a passo da execução](#4-passo-a-passo-da-execução)
5. [Como ler o resultado (quarentena + reconciliação)](#5-como-ler-o-resultado)
6. [Idempotência: rodar de novo é seguro](#6-idempotência)
7. [Troubleshooting](#7-troubleshooting)
8. [Como estender para novas tabelas](#8-como-estender-para-novas-tabelas)
9. [Glossário](#9-glossário)

---

## 1. Visão geral em 1 minuto

```
   dump.sql (legado)                          banco `core` (destino, RDS/MySQL 8.4)
        │                                                  ▲
        ▼                                                  │ só dado VÁLIDO
  ┌───────────────┐   SELECT    ┌──────────┐   Aggregate   │
  │ MySQL efêmero │ ──────────▶ │  mapper  │ ─ .create() ─▶ │ (via port público, idempotente)
  │  (em RAM,     │  read-only  │ (regras) │       │        │
  │   Docker)     │             └──────────┘       │ Result.error
  └───────────────┘                                ▼
        ▲                                    ┌──────────────┐
        │ restaurado do dump                 │  QUARENTENA  │  (.jsonl: resumo + detalhe)
        └── teardown automático (RAM)        └──────────────┘
```

- **Fonte:** o dump é restaurado num **MySQL efêmero rodando em RAM** (container Docker que se
  autodestrói no fim). Nunca lemos a produção ao vivo, e o dump nunca fica em disco.
- **Transformação:** cada linha é traduzida e **validada pelo domínio** (`Aggregate.create(...)`).
- **Destino:** só o que passou é gravado no banco `core`, através de um **port** que é idempotente
  (correlaciona por `legacy_id`, nunca duplica, nunca sobrescreve).
- **Auditoria:** o que não passou vai para **quarentena** com o motivo; no fim, a **reconciliação**
  prova que toda linha lida foi contabilizada (`lidas = migradas + quarentena + já existiam`).

Local do código: **`core-api/scripts/etl/`**.

---

## 2. Como o script funciona por dentro

O ETL é um **pipeline de funções puras** (sem `throw`; tudo devolve `Result<T, E>`), costuradas na ordem
abaixo. Cada peça tem uma responsabilidade única.

| # | Etapa | Arquivo | O que faz |
|---|---|---|---|
| 1 | **Restore** | `scripts/etl/legacy/restore.ts` + `compose.etl.yaml` | Sobe o MySQL efêmero, restaura o dump por streaming, cria um usuário **somente-leitura** (`etl_ro`), e **garante o teardown** no `finally` (`docker compose down -v`). Tudo em RAM (`tmpfs`). |
| 2 | **Connect** | `scripts/etl/legacy/connect.ts` | Abre a conexão `mysql2` como `etl_ro`, com `multipleStatements: false` (anti-SQL-injection) e `timezone: 'Z'` (UTC). |
| 3 | **Read** | `scripts/etl/legacy/reader.ts` | `SELECT *` por tabela e decodifica linha a linha. |
| 4 | **Decode** | `scripts/etl/legacy/decode.ts` + `rows.ts` | Converte a linha crua (`Record<string, unknown>`) em um tipo forte (`LegacyXRow`), **sem `any`**. Rejeita tipo errado e datas-zero (`0000-00-00`). **Nunca lê `password`/segredos.** |
| 5 | **Map** | `scripts/etl/mappers/*.mapper.ts` | O coração. Traduz os campos legados para os **Value Objects** do domínio (`Cnpj`, `Cpf`, `Email`, `Money`…), traduz vocabulário de enum (camada anticorrupção), resolve as FKs (via o de-para int→UUID) e chama **`Aggregate.create(...)`**. Acumula **todos** os erros da linha (não para no primeiro). |
| 6 | **Write** | `src/modules/<m>/public-api/etl.ts` (port) | Único ponto de escrita. `provision(aggregate)`: procura por `legacy_id`; se não existe, faz `INSERT`; se existe, devolve `already-exists` (**nunca UPDATE**). |
| 7 | **Quarantine** | `scripts/etl/quarantine/reason.ts` | Toda falha (decode, mapper ou port) vira um motivo tipado e é gravada em **duas** trilhas (ver §5). Não aborta o lote. |
| 8 | **Reconcile** | `scripts/etl/reconcile.ts` | Conta por entidade: `read`, `migrated`, `quarantined`, `alreadyExists`, e valida o balanço. |
| — | **Orquestração + CLI** | `scripts/etl/orchestrate.ts`, `main.ts` | `orchestrate` costura tudo na **ordem topológica das FKs** (pais antes de filhos) e mantém o mapa `legacyId → UUID`. `main.ts` é o entrypoint CLI (`--dump`, `--dry-run`). |

### Por que passar pelo domínio? (a exigência central)

Porque as regras de negócio vivem **no domínio**, não no banco. Se o ETL fizesse `INSERT` direto, um
CNPJ inválido ou um valor monetário corrompido entraria e só quebraria depois, em produção. Ao chamar
`Aggregate.create(...)`, o mesmo código que valida um cadastro novo valida o dado legado — e **barra na
porta**. O banco novo nasce 100% consistente com as invariantes do sistema.

> **Validação estrita (`create`) vs. reconstituição (`rehydrate`):** este runbook assume `create`/`register`
> (revalida **todas** as regras de negócio, como se o registro nascesse agora). É mais rígido — rejeita
> mais dado sujo — e é o comportamento desejado para a migração. Algumas entidades já migradas usam
> `rehydrate` (aceita estados já existentes); ao estender, prefira `create` salvo decisão explícita.

---

## 3. Pré-requisitos

### 3.1 Host de execução
Este ETL **precisa de Docker no host** (para o MySQL efêmero). Portanto roda numa **instância EC2 com
Docker** (ou VM equivalente) — **não** em Fargate puro (que não faz docker-in-docker).

- **Node 24+** e **pnpm 11** (o projeto pina `node >=24`, `pnpm >=11 <12`).
- **Docker** ativo (`systemctl enable --now docker`).
- Código do `core-api` disponível (clone do repo **ou** a imagem do ECR com o repo dentro).
- Espaço em RAM para o MySQL efêmero (o dump é pequeno — ~1–2 MB; folga de 1 GiB basta).

### 3.2 Segredos (nunca em texto no shell/log)
Lidos do **AWS Secrets Manager** em produção (ou docker secrets no local):

| Segredo | Para quê |
|---|---|
| `ETL_CORE_CONNECTION_STRING` | conexão com o banco **`core`** de destino (RDS) |
| dump legado | arquivo `.sql`, copiado para a instância, **read-only** |

### 3.3 O schema de destino já tem que existir
O ETL **grava** no banco `core`, mas **não cria** as tabelas. Rode o job de migração de schema **antes**:

```bash
pnpm job:migrate          # aplica as migrations Drizzle dos módulos no banco `core`
```

Na pipeline AWS isso é a ECS Task `migrate` (roda antes deste ETL).

---

## 4. Passo a passo da execução

> Todos os comandos rodam a partir da raiz do `core-api`, na instância EC2/VM com Docker.

### Passo 1 — Obter e conferir o dump
Copie o dump para a instância (ex.: via `scp`/S3) num diretório read-only. Confirme que é o dump certo:

```bash
ls -lah /data/dump_prod.sql
head -5 /data/dump_prod.sql        # deve dizer "MySQL dump ... Server version 8.4.x"
```

### Passo 2 — Normalizar o nome do database (importante!)
O dump de produção **cria o database `abc-erp-financeiro-prod`**, mas o ETL espera o database `legacy`.
Escolha **uma** das opções:

- **(a) Editar o dump** — remover as linhas `CREATE DATABASE`/`USE` (o `restore.ts` já cria o `legacy`):
  ```bash
  # gera uma cópia normalizada, sem tocar no original
  grep -vE '^(CREATE DATABASE|USE )' /data/dump_prod.sql > /data/dump_legacy.sql
  ```
- **(b)** Ajustar `restore.ts`/`reader.ts` para usar o nome real do database. (Decisão de código —
  documente qual foi usada.)

### Passo 3 — Dry-run (ensaio sem gravar nada)
**Sempre** rode o dry-run primeiro. Ele executa todo o pipeline (restaura, lê, valida) mas **não grava**
no destino — só conta quantas linhas migrariam e quantas cairiam em quarentena.

```bash
node scripts/etl/main.ts --dump /data/dump_legacy.sql --dry-run
```

Saída esperada: um relatório de reconciliação por entidade (ver §5). Nenhuma conexão de escrita é aberta.

### Passo 4 — Revisar a quarentena
Antes de valer, olhe o **resumo** da quarentena (sem PII, versionável):

```bash
cat .tmp/etl-quarantine/quarantine.summary.jsonl
```

Cada linha é `{ "entity": "...", "tag": "...", "field": "..." }`. Se houver muita rejeição inesperada,
**pare e investigue** (ver §7) antes de rodar de verdade.

### Passo 5 — (Opcional) Diagnóstico de duplicatas
Confere, no dump, se há valores duplicados nas chaves que o destino exige como `UNIQUE`
(cnpj/cpf/email/identifierCode…). Saída agregada, PII-free:

```bash
PROD_DUMP=/data/dump_legacy.sql pnpm run etl:check-duplicates
```

### Passo 6 — Execução real
Só depois de o dry-run estar limpo. Passe a connection string do destino via env (não a ecoe):

```bash
ETL_CORE_CONNECTION_STRING="$(cat /run/secrets/etl_core_connection_string)" \
  node scripts/etl/main.ts --dump /data/dump_legacy.sql
```

O MySQL efêmero sobe, restaura, o ETL migra o que é válido, quarentena o resto, e o container é
destruído automaticamente (`down -v`) no fim — mesmo se der erro.

### Passo 7 — Validar (portão de qualidade)
- Confirme a **reconciliação balanceada** (§5) — nenhuma linha "sumiu".
- Para tabelas com dinheiro, confira **somas de controle** origem × destino:
  ```sql
  -- no legado (efêmero) e no core: devem bater
  SELECT COUNT(*) qtd, COALESCE(SUM(<coluna_valor>),0) soma FROM <tabela>;
  ```
- Amostre ~20 registros manualmente por entidade crítica.

---

## 5. Como ler o resultado

### 5.1 Reconciliação (a prova de que nada se perdeu)
Para cada entidade, o ETL conta 4 baldes e exige que fechem:

```
read = migrated + quarantined + alreadyExists
```

Se essa igualdade não bater (`isBalanced === false`), **algo foi lido e não contabilizado** — é bug, não
prossiga. `alreadyExists` só aparece em re-execuções (idempotência).

### 5.2 Quarentena (duas trilhas — por segurança de PII)
Cada registro rejeitado é gravado em **dois** arquivos:

| Arquivo | Conteúdo | Pode versionar? |
|---|---|---|
| `.tmp/etl-quarantine/quarantine.summary.jsonl` | só `{ tag, field }` — **sem o valor que falhou** | ✅ sim (PII-free) |
| `.tmp/etl-quarantine/quarantine.detail.jsonl` | inclui o valor tentado (**PII potencial**) | ❌ não — fica em `.tmp/` (gitignored) |

Motivos possíveis (`tag`): `CnpjInvalid`, `CpfInvalid`, `EmailInvalid`, `EnumUnknown`,
`RequiredFieldMissing`, `Overflow`, `DateInvalid`, `PortError` (falha ao gravar, ex.: violação de
`UNIQUE` no destino = dado duplicado no legado). O `field` diz **qual coluna** falhou.

---

## 6. Idempotência

Rodar o ETL **duas vezes é seguro e não duplica nada.** Como funciona:

- Toda tabela de destino tem uma coluna **`legacy_id`** com índice `UNIQUE`.
- Ao gravar, o port faz `SELECT ... WHERE legacy_id = ?`: se já existe, devolve `already-exists` e
  **não faz nada** (jamais `UPDATE` — não sobrescreve dado já migrado/corrigido).
- Logo, na 2ª rodada tudo cai em `alreadyExists` e a reconciliação continua balanceada.

Isso permite re-executar após corrigir um problema, sem medo de estragar o que já entrou.

---

## 7. Troubleshooting

| Sintoma | Causa provável | Correção |
|---|---|---|
| `Unknown database 'legacy'` no restore | dump cria `abc-erp-financeiro-prod`, não `legacy` | Passo 2 (normalizar o dump) |
| Container do MySQL efêmero não sobe | Docker inativo / porta `3309` ocupada | `systemctl status docker`; liberar a porta; conferir `compose.etl.yaml` |
| `caching_sha2_password` / auth falha | MySQL 8.4 exige TLS no fast-path | o `compose.etl.yaml` já usa `mysql_native_password=ON` p/ o `etl_ro`; não alterar |
| Quarentena altíssima numa entidade | validação estrita barrando dado sujo (float→cents, enum, CNPJ) | esperado; decidir por entidade: corrigir no mapper (tradução/backfill) **ou** aceitar rejeição |
| `PortError` com `integrity-violation` | valor duplicado no legado numa chave `UNIQUE` do destino | rodar `etl:check-duplicates`; limpar/deduplicar na origem |
| Reconciliação não fecha | bug de contagem (linha lida sem balde) | não prosseguir; reportar |
| Dado sensível apareceu em log/git | violação de PII | só o `summary` é versionável; `detail` fica em `.tmp/`; **nunca** commitar `.tmp/` |

**Regras de segurança operacional (invioláveis):**
- O dump de produção é **read-only absoluto**; o MySQL efêmero vive em RAM e some no fim (`down -v`).
- **Nunca** logar/commitar PII. `password` do legado **nunca** é lido.
- Leitura da origem sempre com usuário **SELECT-only** e `multipleStatements: false`.

---

## 8. Como estender para novas tabelas

A migração completa cobre **32 tabelas**; o padrão para adicionar cada nova é sempre o mesmo (5 passos):

1. **Forma** — declarar `LegacyXRow` em `scripts/etl/legacy/rows.ts` (camelCase espelhando o DDL;
   **nunca** incluir senha/segredo).
2. **Decode** — escrever `decodeXRow` em `scripts/etl/legacy/decode.ts` com o `makeReader`
   (`reqStr`/`nNum`/`reqDate`…). Tipo errado ou data-zero → falha acumulada.
3. **Mapper** — `scripts/etl/mappers/x.mapper.ts`: parsear campos em VOs com `combine` (acumula todos os
   erros), traduzir enums (mapa anticorrupção), resolver FKs pelo de-para `legacyId→UUID`, e chamar
   **`X.create(props)`**. `Result.error` → `QuarantineReason`.
4. **Port** — expor `provision` no `public-api/etl.ts` do módulo dono (criar o arquivo se o módulo ainda
   não tem — hoje só `auth` e `partners` têm); garantir a coluna `legacy_id UNIQUE` no schema Drizzle.
5. **Orquestração** — adicionar o bloco em `scripts/etl/orchestrate.ts` e a posição em `MIGRATION_ORDER`
   (ordem topológica: pais das FKs primeiro); popular o `Map<legacyId, XRef>` para os dependentes.

> **Ordem importa.** Ex.: `payables` depende de `suppliers`, `accounts` e `contracts` → esses vêm antes.
> Tabelas com auto-referência (`contracts.parentId`, `budget_plans.parentId`) exigem ordenar por
> profundidade ou duas passadas.
>
> **Tabelas que NÃO se migra** (infra/efêmeras do legado): `migrations`, `query-result-cache`, `token`,
> `forgot_password`. Avaliar caso a caso: `bank-record-api` (staging), `share_budget_plans` (CSV/senha),
> `history`/`collaborator_history` (candidatas a virar evento/archive, não tabela).

---

## 9. Glossário

- **Dump:** arquivo `.sql` (mysqldump) com o schema + dados do banco legado.
- **MySQL efêmero:** container Docker que existe só durante o ETL, com os dados em RAM (`tmpfs`),
  destruído no fim. Isola a leitura do legado sem tocar em produção.
- **Value Object (VO):** tipo do domínio que valida a si mesmo (`Cnpj`, `Money`…). É o que barra dado ruim.
- **Aggregate / `create`:** a entidade de negócio e seu construtor validador. `create` revalida todas as
  regras; `rehydrate` reconstitui assumindo estado já válido.
- **`Result<T, E>`:** retorno que é **ou** sucesso (`ok`) **ou** erro (`error`) — sem exceções. O ETL usa
  isso em toda a borda.
- **Port (`public-api/etl.ts`):** a fronteira pública do módulo por onde o ETL grava (respeitando o
  modular monolith — nada acessa o banco de outro módulo direto).
- **`legacy_id`:** coluna no destino que guarda a PK `int` antiga → dá **idempotência** e rastreabilidade.
- **Quarentena:** trilha de registros rejeitados, com o motivo, para reprocessar/corrigir depois.
- **Reconciliação:** contagem que prova que toda linha lida foi migrada, quarentenada ou já existia.
- **Dry-run:** execução de ensaio que valida tudo mas não grava (`--dry-run`).

---

### Referências
- Código do ETL: `core-api/scripts/etl/` · MySQL efêmero: `core-api/compose.etl.yaml`
- Ports de escrita: `core-api/src/modules/{auth,partners}/public-api/etl.ts`
- Runbook da execução real em VM: `docs/runbooks/etl-legacy-to-core-on-incus-vm.md`
- Pipeline AWS: `docs/runbooks/ci-cd-pipeline.md` · `docs/runbooks/aws-ecs-architecture-by-layer.md`
- Regras de banco (destino): ADR-0014 (isolamento), ADR-0018/0020 (mapeamentos canônicos: UUID, Money cents, sem JSON/ENUM)
