[← Voltar para `docs/`](../README.md)

# 🚚 Runbook — Cutover de dados legado → core-api (produção)

| | |
|---|---|
| **Tipo** | Runbook de cutover (procedimento sequencial de produção) + gates de aceite + rollback de dados |
| **Status** | 🔵 PLANEJADO — mecanismo validado ponta-a-ponta em **lab** (VM Incus `db-migrate`, 2026-07-02) para os **5 domínios**; **ainda não executado contra produção AWS**. Promover para 🟢 após o 1º cutover real. |
| **Donos** | Time de Infra (RDS/EC2/Secrets/janela) · Tech Lead core-api (writers/reconciliação) · P.O./banca (insumos de negócio + aceite) |
| **Público** | Dev + Infra de plantão — escrito p/ quem **nunca rodou o ETL** conseguir executar o cutover sem improvisar |
| **Decisão-mãe** | [ADR-0003 — Produção em AWS ECS](../adr/0003-producao-aws-ecs.md) · regras de banco de destino: ADR-0014/0018/0020 |
| **Pré-leitura OBRIGATÓRIA** | [`dump-migration.md`](dump-migration.md) (o **mecanismo** do ETL — este runbook NÃO o reexplica) |
| **Última atualização** | 2026-07-02 |

> **O que este runbook é:** o procedimento de **cutover em produção** — a ordem cross-módulo,
> os gates de prontidão, a reconciliação de aceite, a janela/freeze e o rollback de **dados**.
>
> **O que este runbook NÃO é:** um tutorial do ETL. O pipeline de 8 etapas, a quarentena
> dupla, a idempotência por `legacy_id`, o dry-run e a normalização do dump vivem em
> [`dump-migration.md`](dump-migration.md). O de-para campo-a-campo vive em
> [`../migration-mapping/`](../migration-mapping/). **Leia `dump-migration.md` antes deste.**
>
> **A parte mais chata (e mais importante)** são as §6 (reconciliação/aceite) e §11 (rollback).
> Se você só tem 5 minutos, leia a §3 (ordem) e a §6 (portão de qualidade).

---

## Índice

- [0. TL;DR — o cutover em uma tela](#0-tldr)
- [1. O que mudou desde o ensaio de lab](#1-o-que-mudou)
- [2. Pré-requisitos e gates de prontidão (bloqueiam o cutover)](#2-pre-requisitos)
- [3. Ordem de execução (a regra dura)](#3-ordem)
- [4. Preparo do insumo (dump de produção)](#4-preparo)
- [5. Execução passo a passo](#5-execucao)
- [6. Reconciliação e aceite (o portão de qualidade)](#6-reconciliacao)
- [7. Revisão manual obrigatória](#7-revisao-manual)
- [8. Adoção de órfão (procedimento)](#8-adocao-de-orfao)
- [9. Pós-carga](#9-pos-carga)
- [10. Janela de cutover, freeze e go-live](#10-janela)
- [11. Rollback de DADOS](#11-rollback)
- [12. Troubleshooting](#12-troubleshooting)
- [13. Known issues / gates de dados](#13-known-issues)
- [14. Glossário](#14-glossario)
- [15. Referências](#15-referencias)

---

## 0. TL;DR

O cutover carrega o dump do ERP legado (`abc-erp-financeiro-prod`, MySQL 8.4 no **Google
Cloud SQL**) para o `core` novo (**RDS MySQL 8.4** na AWS), **100% via domínio** — nenhum
`INSERT`/`UPDATE` de dado de negócio na mão. São **três writers** rodados em ordem:

```
1. runEtl              → parceiros (suppliers/financiers/collaborators) + usuários/roles
2. runContractsEtl     → programas + contratos          (produz o de-para de contratos)
3. runFinancialEtl     → contas-cedente + payables      (consome o de-para de contratos)
```

Cada um é **idempotente** (re-run seguro; 2ª rodada = tudo `alreadyExists`). O cutover **só é
aceito** se o balanço `read = migrated + quarantined + alreadyExists` fechar em toda onda **e**
as somas de controle de negócio baterem com o legado (§6). O legado nunca é escrito; rollback
= restore do snapshot do `core` (§11).

> **Regras de segurança operacional (invioláveis):**
> - O dump de produção é **read-only absoluto**. Nenhuma escrita volta ao legado.
> - O dump contém **PII** (CPF, e-mail, endereço, dado sensível de colaborador). Guardar
>   cifrado, com checksum; **nunca** logar/commitar. A coluna `password` do legado **nunca** é lida.
> - O ETL escreve num MySQL efêmero em RAM para ler o legado — esse container é **descartado**
>   ao fim (`down -v`). Confirme o descarte (§9).

---

## 1. O que mudou desde o ensaio de lab {#1-o-que-mudou}

O runbook [`etl-legacy-to-core-on-incus-vm.md`](etl-legacy-to-core-on-incus-vm.md) é o **diário
de bordo** de uma execução de lab que cobria **só auth + partners** (`runEtl`). Desde então
(PR **#336**, branch `feat/etl-legacy-migration` → `dev`) foram entregues os **dois writers que
faltavam**, e os 5 domínios foram validados ponta-a-ponta no lab (VM `db-migrate`) com
reconciliação ao centavo:

| Writer | Entrypoint | Cobre | Novidade-chave |
|---|---|---|---|
| `runEtl` | `core-api/scripts/etl/main.ts` | suppliers, financiers, collaborators, users+roles | (já existia) |
| `runContractsEtl` | `core-api/scripts/etl/contracts/main.ts` | programas, contratos | normaliza nº legado (Pacote A); reconcilia `ctr_contract_seq`; emite o **de-para de contratos** |
| `runFinancialEtl` | `core-api/scripts/etl/financial/main.ts` | contas-cedente, payables → Documentos/Payables | idempotência por `fin_documents.legacy_id` (**migration 0030**) com **adoção de órfão**; aprovador via join `collaborator→email→user` |

⚙️ **Nota técnica:** o `runContractsEtl` produz o arquivo `.tmp/etl-contracts/de-para.jsonl`
(mapa `contract_legacy_id → uuid`). O `runFinancialEtl` **consome** esse arquivo via
`--contracts-depara` para resolver `contract_ref` dos payables. Por isso a ordem 2→3 é dura.

📌 **Recomendação p/ a Infra:** o de-para de contratos é um **artefato de estado entre ondas**.
Se as ondas 2 e 3 rodarem em execuções/hosts diferentes, **transporte o `de-para.jsonl`** da
onda 2 para a onda 3. Perdê-lo faz o financeiro tratar todo payable com contrato como
`contract_ref` ausente → quarentena em massa.

---

## 2. Pré-requisitos e gates de prontidão (bloqueiam o cutover) {#2-pre-requisitos}

Não inicie o cutover sem **todos** os itens abaixo. Cada gate é `[ ]` — a migração é abortada se qualquer um falhar.

### 2.1 Onde o ETL roda (crítico — não é Fargate puro)

⚠️ O ETL sobe um **MySQL efêmero em Docker** para ler o legado (`compose.etl.yaml`). **Fargate
não faz docker-in-docker.** Portanto o cutover **NÃO roda como uma ECS Task Fargate comum**.

- [ ] Instância com **Docker + Node 24 + pnpm 11**: uma **EC2 dedicada** de migração (recomendado:
      efêmera, na mesma VPC do RDS `core`, security group liberando 3306 do RDS) **ou** a VM de
      migração do lab com rota até o RDS. Ver [`aws-ecs-architecture-by-layer.md`](aws-ecs-architecture-by-layer.md).
- [ ] A instância alcança o RDS `core` (`ETL_CORE_CONNECTION_STRING`) e tem espaço em RAM para o
      MySQL efêmero (o dump atual são ~1,3 MB / 32 tabelas — trivial; dimensione para o volume real).

### 2.2 Schema de destino pronto (migrations)

- [ ] O database `core` do RDS **existe e está migrado**. Rodar a Task `migrate` **antes**
      (`src/jobs/migrate/run.ts` — ver [`ci-cd-pipeline.md`](ci-cd-pipeline.md)). Sem isso, o
      core-api entra em crash-loop e o ETL falha (Troubleshooting T-2).
- [ ] A migration **`0030`** (`fin_documents.legacy_id` + UNIQUE) está aplicada — é **pré-requisito
      da idempotência financeira**. Confira: `SHOW COLUMNS FROM fin_documents LIKE 'legacy_id';`
      deve retornar 1 linha.
- [ ] Seed de referência aplicado (categorias/centros de custo do financeiro) — enquanto **D9**
      (categorias legadas) não migra, os documentos entram com `category_ref`/`cost_center_ref` nulos.

### 2.3 Insumos de negócio (senão viram quarentena silenciosa)

Cada pendência abaixo **barra registros reais**. Resolver **na origem** (legado) antes de tirar o dump:

- [ ] **D1** — 2 CPFs inválidos (users internos, falham dígito verificador) + 1 e-mail de
      fornecedor malformado, corrigidos no legado. Sem isso: 2 usuários e 1 supplier em quarentena.
- [ ] **D7** — 5 tipos de retenção (ISS/IRRF/INSS/CSRF) informados p/ os payables com `taxValue > 0`.
      Sem isso: 5 payables em quarentena `retention_type`.
- [ ] **D6** — convênios Bradesco reais das 5 contas-cedente. Sem isso: entram com `convenio='LEGADO'`
      (placeholder auditado; **não** bloqueia, mas registre a dívida).
- [ ] **D9** (não bloqueia esta onda): seed com as categorias legadas. A categorização legada de
      cada documento fica **preservada no de-para** até isso existir.

### 2.4 Acessos e segredos

- [ ] `ETL_CORE_CONNECTION_STRING` (RDS `core`, usuário com DDL+DML) — via **AWS Secrets Manager**,
      nunca em texto. Formato: `mysql://<user>:<pw>@<rds-endpoint>:3306/core`.
- [ ] `ETL_CEDENTE_DOCUMENT` — CNPJ da organização (D6; obrigatório no domínio da conta-cedente).
- [ ] Acesso **read-only** ao snapshot/réplica do legado para tirar o dump (§4).
- [ ] Snapshot RDS do `core` **imediatamente antes** do cutover (restore point do rollback — §11).

### 2.5 Prontidão de código

- [ ] PR **#336** mergeado (os 3 writers). Confirme na instância: `ls core-api/scripts/etl/{contracts,financial}/main.ts`.
- [ ] Janela de manutenção e freeze do legado acordados (§10).

---

## 3. Ordem de execução (a regra dura) {#3-ordem}

A ordem é **topológica**: cada onda remapeia IDs (`legacy_id` / de-para) da anterior. **Não inverta.**

```
                 ┌─────────────────────────────────────────────┐
   dump legado → │  (0) job:migrate  — schema do core pronto    │
                 └─────────────────────────────────────────────┘
                                     │
   ┌─────────────────────────────────┼─────────────────────────────────┐
   ▼                                 ▼                                 ▼
(1) runEtl                     (2) runContractsEtl              (3) runFinancialEtl
 parceiros + users              programas + contratos            cedentes + payables
 → auth_user, par_*             → prg_programs, ctr_contracts     → fin_cedente_accounts,
   (legacy_id UNIQUE)             (+ de-para.jsonl)                 fin_documents/fin_payables
                                                                   consome:
   remap por legacy_id  ─────────────►  remap supplier/contract ──►  de-para de contratos
```

Por que a ordem importa, concretamente:
- **Contratos** referenciam `supplierId`/`programId` → precisa de **parceiros e programas já no `core`**.
- **Financeiro** referencia `supplierId`, `contractId` e o **aprovador** (join que passa por
  `collaborators`+`users`) → precisa de **parceiros, usuários e contratos já no `core`**.
- Rodar o financeiro antes dos cadastros faz o aprovador nascer degradado e o re-run **não corrige**
  (o provisionamento é *skip-never-update*).

---

## 4. Preparo do insumo (dump de produção) {#4-preparo}

⚠️ O legado é **Google Cloud SQL**; o destino é **AWS RDS**. É uma migração **cross-cloud** — o dump
é a ponte.

**4.1 — Tirar o dump de uma RÉPLICA/snapshot** (nunca do primário em pico):

```bash
mysqldump -h <replica-cloudsql> -u <ro-user> -p \
  --single-transaction --quick --set-gtid-purged=OFF \
  --routines=false --triggers=false --events=false \
  abc-erp-financeiro-prod > dump_prod_$(date +%Y%m%d).sql
```

**4.2 — Checksum + guarda cifrada** (PII):

```bash
sha256sum dump_prod_*.sql | tee dump_prod.sha256   # registrar no ticket do cutover
# guardar cifrado em bucket restrito; NÃO deixar em disco não-cifrado
```

**4.3 — Levar à instância de migração** por canal seguro (S3 privado + IAM read-only, ou cópia
efêmera). A cópia local é **apagada na §9**.

**4.4 — Normalizar o nome do database** (o reader do ETL espera o schema `legacy`; o `USE` do dump
sobrescreveria o alvo — Troubleshooting T-3):

```bash
sed -e '/^CREATE DATABASE/d' -e '/^USE `abc-erp-financeiro-prod`/d' \
    dump_prod.sql > dump_prod.etl.sql
```

**Resultado:** `dump_prod.etl.sql` sem linhas `CREATE DATABASE`/`USE`. Nenhum dado é alterado
(as seções `INSERT` são idênticas — verificável por `diff <(grep '^INSERT' dump_prod.sql) <(grep '^INSERT' dump_prod.etl.sql)` → vazio).

---

## 5. Execução passo a passo {#5-execucao}

> **Sempre `--dry-run` de cada onda ANTES da carga real.** O dry-run valida, monta a
> reconciliação e escreve os artefatos de quarentena **sem persistir dado** (só aplica migrations
> DDL ao abrir os ports; o destino não é consultado, então já-migrados aparecem como `migrated`).

Setup de ambiente na instância:

```bash
cd core-api
export ETL_CORE_CONNECTION_STRING="mysql://<user>:<pw>@<rds-endpoint>:3306/core"
export ETL_CEDENTE_DOCUMENT="<CNPJ-da-organizacao>"
NODE="node --experimental-strip-types --enable-source-maps --no-warnings"
DUMP=/caminho/dump_prod.etl.sql
```

### Onda 1 — Parceiros e usuários

```bash
# dry-run
$NODE scripts/etl/main.ts --dry-run --dump $DUMP
# carga real (após revisar o dry-run)
$NODE scripts/etl/main.ts --dump $DUMP
```

**Resultado esperado (formato; números do lab como referência):**

```
ETL Parceiros — reconciliacao:
  suppliers: read=100 migrated=99 quarantined=1 alreadyExists=0
  financiers: read=0 migrated=0 quarantined=0 alreadyExists=0
  collaborators: read=91 migrated=91 quarantined=0 alreadyExists=0
  users: read=14 migrated=12 quarantined=2 alreadyExists=0
```

⚠️ `suppliers quarantined=1` = o e-mail inválido do **D1** (resolva na origem para zerar).
`users quarantined=2` = os 2 CPFs inválidos do **D1**. Se D1 foi resolvido, esses zeram.

### Onda 2 — Programas e contratos

```bash
$NODE scripts/etl/contracts/main.ts --dry-run --dump $DUMP
$NODE scripts/etl/contracts/main.ts --dump $DUMP
```

**Resultado esperado (referência do lab):**

```
ETL Contratos — reconciliacao:
  programs: read=2 migrated=2 quarantined=0 alreadyExists=0
  contracts: read=39 migrated=38 quarantined=1 alreadyExists=0
  ctr_contract_seq: 2025→2, 2026→38
```

⚠️ `contracts quarantined=1` = o cadastro abortado (valor 0 + código duplicado), excluído por
allowlist (`ExcludedByDecision`). É **esperado** — confirme que é o mesmo `legacy_id` na quarentena.
✅ Guarde o `.tmp/etl-contracts/de-para.jsonl` para a onda 3.

### Onda 3 — Financeiro

```bash
$NODE scripts/etl/financial/main.ts --dry-run --dump $DUMP \
  --contracts-depara .tmp/etl-contracts/de-para.jsonl
$NODE scripts/etl/financial/main.ts --dump $DUMP \
  --contracts-depara .tmp/etl-contracts/de-para.jsonl
```

**Resultado esperado (referência do lab):**

```
ETL Financeiro — reconciliacao:
  accounts: read=5 migrated=5 quarantined=0 alreadyExists=0
  payables: read=52 migrated=45 quarantined=7 alreadyExists=0
  por estado: open=6 approved=36 draft=3
  soma liquida migrada (Open/Approved): 210633821 cents
```

⚠️ `payables quarantined=7` = 2 excluídos (parcelados de teste) + 5 sem tipo de retenção (**D7**).
Se D7 foi resolvido, cai para 2. Os 3 `draft` são payables incompletos no legado (líquido 0 / sem
vencimento) — nascem Draft por design, **não** é erro.

---

## 6. Reconciliação e aceite (o portão de qualidade) {#6-reconciliacao}

O cutover **não é aceito** até os DOIS níveis abaixo passarem e o responsável assinar.

### 6.1 Reconciliação TÉCNICA (por onda, automática no relatório)

- [ ] `read = migrated + quarantined + alreadyExists` fecha em **toda** entidade de **toda** onda.
- [ ] Cada linha da quarentena é **explicada** (allowlist, insumo de negócio pendente, dado inválido
      conhecido) — zero surpresas.

### 6.2 Reconciliação de NEGÓCIO (origem × destino — SQL manual)

Compare agregados de negócio entre o legado (dump restaurado) e o `core`. O critério é **igualdade
exata** das somas de controle, descontando quarentenados/excluídos:

| Controle | Legado (`abc-erp-financeiro-prod`) | Core (`core`) | Deve bater |
|---|---|---|---|
| Nº fornecedores ativos | `SELECT COUNT(*) FROM suppliers WHERE active=1` | `SELECT COUNT(*) FROM par_suppliers WHERE active=1` | = (menos quarentenados) |
| Soma valor de contratos | `SELECT ROUND(SUM(totalValue),2) FROM contracts` (menos excluídos) | `SELECT SUM(original_value_cents)/100 FROM ctr_contracts` | = |
| Contratos por status | `contractStatus` | `ctr_contracts.status` (Active/Terminated) | mapa D4 |
| **Soma líquida a pagar** | `SELECT ROUND(SUM(liquidValue),2) FROM payables` **menos** drafts+excluídos+retenções | `SELECT SUM(net_value)/100 FROM fin_documents WHERE status IN ('Open','Approved')` | = |
| Nº documentos aprovados | `payables WHERE payableStatus='APROVADO'` | `fin_documents WHERE status='Approved'` | = |

**Baseline do lab (2026-07-02) — troque pelos números da SUA produção:**
contratos **R$ 3.501.455,00**; financeiro líquido migrado **R$ 2.106.338,21**.

- [ ] Todas as somas de controle batem (registre os números reais no ticket).
- [ ] **Assinatura do responsável de negócio** (P.O./banca) sobre a tabela preenchida = *aceite do cutover*.

📌 **Recomendação p/ a Infra:** rode a reconciliação de negócio **com o dump restaurado no mesmo
MySQL efêmero** que o ETL usou (ele ainda está de pé se você não derrubou) — garante que origem e
destino são comparados sobre exatamente os mesmos dados que entraram.

---

## 7. Revisão manual obrigatória {#7-revisao-manual}

Antes de declarar o cutover aceito, inspecione os artefatos (`.tmp/etl-*/`):

- [ ] **`adoptedOrphan: true`** no de-para financeiro — cada documento **adotado** (ver §8) foi
      conferido um a um. Adoção é segura por design, mas merece olho humano no cutover.
- [ ] **`statusDivergence: true`** — o plano do ETL diverge do estado já no destino. Investigar
      cada caso (geralmente = dado corrigido na origem entre dois runs).
- [ ] **Quarentena** (`quarantine.summary.jsonl`, PII-free) — cada linha é esperada.
- [ ] **Aprovações órfãs** (`orphan-approval` no de-para) — payables aprovados-e-revertidos no
      legado sem trilha; decidir se precisam de tratamento manual.
- [ ] O detalhe com PII (`quarantine.detail.jsonl`) fica **gitignored** e é descartado com a instância.

---

## 8. Adoção de órfão (procedimento) {#8-adocao-de-orfao}

**O que é um "órfão".** Duas situações distintas usam a palavra:

1. **Órfão de referência** (dado): um filho aponta para um pai **ainda não migrado** — ex.: um
   contrato cujo `supplierId` não existe no `core`. → cai em **quarentena** (`supplier_ref`/
   `contract_ref` ausente). **Correção:** garantir a ordem da §3; rodar a onda do pai; **re-rodar a
   onda do filho** (idempotente) — agora o remap resolve e o filho entra. É assim que se "adota" um
   órfão de referência: **re-run em ordem**.

2. **Órfão de janela `save→mark`** (infra, só no financeiro): se a instância cair **entre** criar o
   documento (`save`) e gravar a correlação (`markDocumentLegacyId`), fica um documento no `core`
   **sem `legacy_id`**. → No re-run, o `runFinancialEtl` procura um documento sem `legacy_id` com
   **mesmo número + fornecedor + valor bruto** e o **adota** (marca a correlação) em vez de duplicar.
   Aparece no de-para como `adoptedOrphan: true`. **Correção: nenhuma ação — apenas re-rode a onda
   financeira**; a adoção é automática e o §7 pede a conferência humana.

⚠️ **Ponto de atenção do match de adoção:** ele usa `número + fornecedor + valor`. Num **reload
pós-go-live** (workflow "corrigir na origem e recarregar"), um documento **orgânico** (criado no
core-api, sem `legacy_id`) que coincida nos três campos seria adotado. Por isso: **todo
`adoptedOrphan: true` é revisado manualmente no cutover** (§7). Fora de um cenário de crash, a lista
deve ser vazia.

---

## 9. Pós-carga {#9-pos-carga}

```bash
# Read-models do dashboard (o ETL não emite eventos de projeção — backfill é a via)
$NODE src/jobs/financial/payable-view-backfill/run.ts       # env FINANCIAL_DATABASE_URL
$NODE src/jobs/financial/supplier-view-backfill/run.ts       # env PARTNERS_ + FINANCIAL_
```

**Resultado esperado:** `[payable-view-backfill] concluído — N aplicados, 0 falhas, 0 pulados`.

- [ ] Backfills verdes; dashboards de contas a pagar populados.
- [ ] **Preservar** `de-para.jsonl` + `quarantine.summary.jsonl` de cada onda em storage de auditoria
      (correlação permanente legado↔novo). O `detail.jsonl` (com PII) **não** é preservado fora do
      ambiente isolado.
- [ ] **Descartar** o MySQL efêmero e a cópia local do dump:
      ```bash
      docker compose -f compose.etl.yaml down -v   # remove container + volume em RAM
      shred -u dump_prod*.sql                        # apaga a cópia local com PII
      ```
- [ ] Congelar o dump legado (cifrado, com checksum) como **fonte de auditoria do passado** (ADR-0001).

---

## 10. Janela de cutover, freeze e go-live {#10-janela}

O cutover carrega uma **fotografia** do legado. Escritas no legado **depois** do dump não entram —
por isso a coordenação temporal:

1. **Freeze do legado** — congelar escritas no ERP legado (modo manutenção) no início da janela.
   Define o **ponto de corte** (a fotografia). Comunicar aos usuários.
2. **Dump + cutover** — §4 e §5 sobre a fotografia congelada.
3. **Reconciliação + aceite** — §6 (é o **ponto de não-retorno**: só vire o tráfego após o aceite assinado).
4. **Go-live** — apontar a aplicação para o `core` (env/secret no ECS Service — ver
   [`deploy-and-operations.md §5`](deploy-and-operations.md)). O legado permanece **intacto e
   escrevível** como fallback.
5. **Observação** — monitorar erros/latência por período acordado com o legado ainda de pé. Só
   descomissionar o legado após o aceite do período de observação.

⚠️ **Saldos e datas de corte:** o financeiro migra saldos de abertura das contas-cedente como
`opening_balance` (par coeso com a data). Confirme com a banca a **data de corte** dos saldos antes
do freeze — é uma dúvida aberta em [`../migration-mapping/financial.md`](../migration-mapping/financial.md).

---

## 11. Rollback de DADOS {#11-rollback}

⚠️ **Rollback de dados ≠ rollback de deploy.** O [`deploy-and-operations.md` RB-007](deploy-and-operations.md)
cobre re-promover a Task Definition anterior no ECS — **isso não desfaz dados migrados**. Como o ETL
é *idempotente* e *never-UPDATE*, **re-rodar não reverte nada**. Para reverter dados há duas vias:

**Via A — Restore do snapshot (recomendado, limpa).** Restaurar o RDS `core` do snapshot tirado na
§2.4 (imediatamente antes do cutover). É a via padrão: descarta 100% do que foi migrado, volta ao
estado pré-cutover.

**Via B — Delete cirúrgico por proveniência (só se o snapshot não for viável).** Todo registro
migrado carrega `legacy_id` não-nulo; registros orgânicos têm `legacy_id NULL`. Em tese
`DELETE ... WHERE legacy_id IS NOT NULL` reverte só o migrado — **mas** respeite a ordem inversa das
FKs (financeiro → contratos → parceiros) e valide que nenhum registro orgânico referenciou um
migrado. **Via B é frágil e exige DBA;** prefira sempre a Via A.

**Ponto de não-retorno:** o **go-live** (§10 passo 4). Antes dele, rollback é trivial (Via A). Depois,
já há escritas orgânicas no `core` sobre os dados migrados → rollback vira restore + reconciliação
das escritas do intervalo. Por isso o aceite (§6) precede o go-live.

- [ ] Snapshot pré-cutover existe e o restore foi **testado** (não confie num snapshot não testado).
- [ ] Procedimento de "abortar no meio": se uma onda falha, **não** avance para a próxima; diagnostique
      (§12), corrija, re-rode a onda (idempotente). Só faça rollback se a causa for irrecuperável.

---

## 12. Troubleshooting {#12-troubleshooting}

| Sintoma | Causa provável | Correção |
|---|---|---|
| `Table 'legacy.financiers' doesn't exist` (ou outra tabela) | O `USE \`abc-erp-...\`` do dump sobrescreveu o schema alvo | Normalizar o dump com o `sed` da §4.4 (`dump_prod.etl.sql`) |
| core-api em crash-loop / ETL falha ao abrir port | Database `core` vazio (sem migrations) | Rodar `job:migrate` **antes** (Task `migrate`); conferir a `0030` (§2.2) |
| `Data too long for column 'food_category'` (ou similar) | Valor legado excede o VARCHAR do destino | Known issue **#274**; corrigir o dado na origem ou o schema — ver §13 |
| Onda 2/3 com **remap ausente** em massa (`supplier_ref`/`contract_ref`) | Ordem invertida OU de-para de contratos não transportado | Respeitar §3; passar `--contracts-depara` com o `de-para.jsonl` da onda 2 |
| `payables` com muitos `retention_type` na quarentena | D7 não resolvido (tipos de retenção) | Resolver D7 na origem (§2.3) e re-rodar a onda 3 (idempotente) |
| Muitos `adoptedOrphan: true` sem ter havido crash | Reload sobre documentos orgânicos coincidentes | Revisar cada um (§7/§8); investigar se houve escrita orgânica no intervalo |
| 2ª rodada não dá tudo `alreadyExists` | Algum `legacy_id` não foi marcado (janela save→mark) | Esperado se houve crash: a adoção resolve no re-run; conferir de-para |

Casos de lab detalhados (cloud-init, transferência do repo, port-forward do front) estão em
[`etl-legacy-to-core-on-incus-vm.md` §Troubleshooting](etl-legacy-to-core-on-incus-vm.md).

---

## 13. Known issues / gates de dados {#13-known-issues}

Issues que impactam um go-live limpo (confirmar status antes do cutover):

- [ ] **#274** — `food_category` (VARCHAR curto) truncava collaborators. Verificar se o schema/dado
      já comporta os valores reais.
- [ ] **#275** — `pix_key_type` legado (vocabulário próprio) causava quarentena em massa de
      suppliers. **Resolvido** (o writer traduz `CELLPHONE→phone` etc.); no lab de 2026-07-02
      suppliers migraram 99/100. Confirmar que o fix está no branch do cutover.
- [ ] **#277** — nome de usuário não populado no provisionamento. Verificar impacto no login pós-cutover.
- [ ] **D1/D6/D7/D9** (§2.3) — insumos de negócio pendentes.

---

## 14. Glossário {#14-glossario}

| Termo | Significado |
|---|---|
| **Órfão** | Registro cujo pai (referência) ainda não existe no destino (**órfão de referência**) OU documento sem `legacy_id` por crash na janela save→mark (**órfão de janela**). Ver §8. |
| **Adoção** | Marcar a correlação (`legacy_id`) num documento órfão de janela em vez de criar um novo — evita duplicata em re-run. Sinalizado por `adoptedOrphan: true`. |
| **Ponto de corte** | A fotografia do legado no freeze; escritas posteriores não entram no cutover. |
| **Ponto de não-retorno** | O go-live (virar o tráfego para o `core`); antes dele o rollback é trivial. |
| **Quarentena** | Linha que não migrou, com motivo estruturado (2 trilhas: `summary.jsonl` PII-free versionável, `detail.jsonl` com PII gitignored). Ver `dump-migration.md §5`. |
| **de-para** | Mapa `legacy_id → uuid` (e extras auditáveis) emitido por cada onda; insumo de remap da onda seguinte. |
| **Reconciliação** | Prova de que os dados batem: técnica (`read = migrated + quarantined + alreadyExists`) + de negócio (somas de controle origem×destino). |

---

## 15. Referências {#15-referencias}

- **Mecanismo do ETL (leia antes):** [`dump-migration.md`](dump-migration.md) — pipeline de 8 etapas, quarentena, idempotência, dry-run.
- **Ensaio de lab (auth+partners):** [`etl-legacy-to-core-on-incus-vm.md`](etl-legacy-to-core-on-incus-vm.md).
- **De-para campo-a-campo por módulo:** [`../migration-mapping/`](../migration-mapping/) (`partners.md`, `contracts.md`, `financial.md`, `programs.md`, `budget.md`).
- **Onde roda em prod / recursos AWS:** [`aws-ecs-architecture-by-layer.md`](aws-ecs-architecture-by-layer.md) · [`ci-cd-pipeline.md`](ci-cd-pipeline.md) (Task `migrate`).
- **Rollback de deploy (contraste com o rollback de dados da §11):** [`deploy-and-operations.md` §5.2 / RB-007](deploy-and-operations.md).
- **Decisões:** [ADR-0003](../adr/0003-producao-aws-ecs.md) (prod ECS) · ADR-0014 (isolamento por prefixo) · ADR-0018/0020 (tipos e features SQL) · ADR-0001 (dump legado congelado como auditoria).
- **Código dos writers (PR #336):** `core-api/scripts/etl/{main.ts, contracts/main.ts, financial/main.ts}` · MySQL efêmero: `core-api/compose.etl.yaml`.
- **Documentação do ensaio dos 5 domínios** (mapa, auditoria de transformações, decisões): `bem_comum/database/prod_dump/{mapa-migracao-legado-core.yaml, auditoria-transformacoes-legado.md, relatorio-decisao-3-marteladas.md}`.
