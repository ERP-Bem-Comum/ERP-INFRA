[← Voltar para Runbooks](./README.md)

# 🧵 Consolidação de workers (6→3 processos) + fix de pool — handoff de infra

> **Status:** pronto para aplicar | **Origem:** core-api issue #407 + Incident-0001 (esgotamento de conexões RDS)
> **Depende de:** core-api `dev` ≥ `c0581abc` (PRs #408/#409/#410 mergeados em 2026-07-10)
> **Audiência:** time de plataforma/infra (quem opera o ECS de prod)

---

## 1. Por que isto existe

Em 2026-07-10 o RDS de produção quase esgotou (**56/60 conexões**) — post-mortem em
`core-api/handbook/incidents/0001-prod-rds-connection-exhaustion-2026-07-10.md`. Duas causas:

1. **`idleTimeout` inerte** nos pools (`maxIdle` nunca setado) — conexões ociosas nunca reciclavam.
2. **Proliferação de pools** — cada worker é 1 processo/task com seus próprios pools contra o mesmo RDS.

O core-api corrigiu **as duas** no código (já em `dev`). Esta é a mudança de **deploy** correspondente.

---

## 2. O que mudou no core-api (já mergeado)

| Mudança                                                  | Efeito no deploy                                                                                                                                           | Ação da infra                                      |
| :------------------------------------------------------- | :--------------------------------------------------------------------------------------------------------------------------------------------------------- | :------------------------------------------------- |
| **Fix de pool** (`mysql-pool-config.ts`, PR #409)        | **Transparente.** O `maxIdle < connectionLimit` passa a reciclar conexões ociosas em ~270 s. Nenhuma env/taskdef muda.                                     | Nenhuma — o próximo deploy do core-api já pega.    |
| **Worker-runner** (`src/workers/runner/run.ts`, PR #410) | **Novo entrypoint único** que roda um GRUPO de workers num processo, com **1 pool por connection-string** (dedup). Selecionado por env **`WORKER_GROUP`**. | Trocar os **5 taskdefs de worker por 3** (abaixo). |

Os 5 `run.ts` standalone **continuam funcionando** — o runner é aditivo. Rollback é trivial (§7).

---

## 3. Modelo novo: 5 taskdefs → 3

Antes (5 serviços, 1 `command`/run.ts cada): `outbox-contracts`, `outbox-partners`,
`supplier-projection`, `contract-count-projection`, `email-dispatch`.

Depois (3 serviços, mesmo `command` `src/workers/runner/run.ts`, distinguidos por `WORKER_GROUP`):

| Novo taskdef/serviço          | `WORKER_GROUP` | Workers no processo                                | Secrets (`*_DATABASE_URL` + …)        |             Réplicas             | Substitui                                      |
| :---------------------------- | :------------- | :------------------------------------------------- | :------------------------------------ | :------------------------------: | :--------------------------------------------- |
| `erp-prod-worker-outbox`      | `outbox`       | contracts-outbox, partners-outbox                  | CONTRACTS, PARTNERS                   | **2+** (SKIP LOCKED — escalável) | outbox-contracts, outbox-partners              |
| `erp-prod-worker-projections` | `projections`  | supplier-view, contract-count, **payable-view** ⚠️ | CONTRACTS, PARTNERS, FINANCIAL        |     **1** (não idempotente)      | supplier-projection, contract-count-projection |
| `erp-prod-worker-email`       | `email`        | email-dispatch (auth + partners)                   | AUTH, PARTNERS, SMTP_PASS + envs SMTP |              **1**               | email-dispatch                                 |

Taskdefs novos: `platform/aws-ecs-prod/taskdefs/worker-{outbox,projections,email}.taskdef.json`.
Os 5 antigos permanecem no repo (rollback).

> ⚠️ **`payable-view-projection` ENTRA em prod pela 1ª vez** neste grupo — hoje não tem taskdef (nunca foi
> deployado; o `fin_payable_view` está defasado). Ver §6. Exige backfill inicial (issue rastreada).

---

## 4. Env var nova: `WORKER_GROUP`

- **Valores:** `outbox` | `projections` | `email` (fail-fast: valor inválido → exit 78).
- **Não-secreta.** É o **seletor de qual grupo o processo roda** — substitui os 5 `command` distintos.
- Único diferenciador de instância do MESMO binário (antes só `OUTBOX_CONSUMER_ID` diferenciava os 2 outbox).
- Adicionado ao catálogo `docs/env-and-secrets.reference.yaml` (seção outbox_workers_jobs).

As `*_DATABASE_URL` seguem idênticas (Secrets Manager `erp/prod/<NOME>`). Como TODAS apontam para o mesmo
RDS/db `core`/user `core_app`, o runner deduplica → **1 pool por grupo** (validado no x99: 3 workers → 1 pool).

---

## 5. Passos de deploy (AWS CLI — mesma convenção do §5.1 do deploy-and-operations)

```bash
REGIAO=<REGIAO>; CLUSTER=erp-prod
# 1) Registrar os 3 novos taskdefs (a imagem :sha-<commit> é injetada pelo pipeline, como nos demais)
for g in outbox projections email; do
  aws ecs register-task-definition --cli-input-json file://taskdefs/worker-$g.taskdef.json --region $REGIAO
done
# 2) Criar os 3 novos serviços (sem ELB; awsvpc; subnets/SG iguais aos workers atuais)
#    outbox: desired-count 2 ; projections/email: 1
aws ecs create-service --cluster $CLUSTER --service-name erp-prod-worker-outbox \
  --task-definition erp-prod-worker-outbox --desired-count 2 --launch-type FARGATE \
  --network-configuration "awsvpcConfiguration={subnets=[...],securityGroups=[...],assignPublicIp=DISABLED}" --region $REGIAO
aws ecs create-service --cluster $CLUSTER --service-name erp-prod-worker-projections \
  --task-definition erp-prod-worker-projections --desired-count 1 --launch-type FARGATE \
  --network-configuration "..." --region $REGIAO
aws ecs create-service --cluster $CLUSTER --service-name erp-prod-worker-email \
  --task-definition erp-prod-worker-email --desired-count 1 --launch-type FARGATE \
  --network-configuration "..." --region $REGIAO
# 3) Drenar e remover os 5 serviços antigos (só depois de confirmar os 3 novos RUNNING + logs limpos)
for s in outbox-contracts outbox-partners supplier-projection contract-count-projection email-dispatch; do
  aws ecs update-service --cluster $CLUSTER --service erp-prod-$s --desired-count 0 --region $REGIAO
  aws ecs delete-service  --cluster $CLUSTER --service erp-prod-$s --region $REGIAO
done
```

Log groups novos: `/erp/prod/worker-{outbox,projections,email}` (criar antes, ou o awslogs cria no boot).
Nomes seguem a convenção **family = service = `/erp/prod/<servico>`**.

---

## 6. Antes de aplicar — checklist

> ✅ **Runner validado no x99 em 2026-07-10** — schema dos 7 módulos migrado (`jobs/migrate/run.ts`) + túnel SSH `-L 3306`. Boot + shutdown limpo dos 3 grupos: `outbox` 2/2, `projections` 3/3 (**3 conexões = 1 pool** para 3 workers), `email` 1/1; `WORKER_GROUP` inválido/ausente → **exit 78**; job `payable-view-backfill` **exit 0** contra o schema real. Falta só a execução em **prod** (ops).

- [x] **Validar o runner no x99** com `WORKER_GROUP=outbox|projections|email` reais (boot dos 3 grupos sem exit 78, loops processando) — é a validação end-to-end que faltou.
- [ ] **Backfill do `fin_payable_view`** antes/junto de ativar o grupo `projections` (o payable-view entra em prod pela 1ª vez). Reusar o padrão do `supplier-view-backfill` (job one-shot).
- [ ] **`OUTBOX_CONSUMER_ID` do grupo outbox** é compartilhado (`worker-outbox`) — logs dos 2 outbox se misturam. Aceitável (SKIP LOCKED garante a concorrência), mas registrar follow-up se a observabilidade exigir consumerIds distintos.
- [ ] **Dimensionamento** cpu/memory `256/512` herdado dos workers atuais — o grupo `projections` roda 3 loops num processo; **revisar `Threads_connected`/memória após 24h** e subir para `512/1024` se necessário.
- [ ] Confirmar que o `max_connections` do RDS comporta: 3 grupos × 1 pool × `connectionLimit` × réplicas ≪ 60 (era ~14 pools; agora ~3–4). Folga para DBA/ETL.

---

## 7. Rollback

Os 5 taskdefs/serviços antigos permanecem versionados. Reverter = recriar os 5 serviços a partir dos
taskdefs antigos (`update-service --desired-count`/`create-service`) e zerar os 3 novos. Como a imagem
`:sha` é imutável, não há rebuild.

---

## 8. Referências

- core-api: `handbook/incidents/0001-prod-rds-connection-exhaustion-2026-07-10.md`
- core-api runner: `src/workers/runner/run.ts` · `src/workers/runner/specs.ts` (grupos)
- PRs: #408 (rede chave natural), #409 (fix pool), #410 (worker-runner)
- Este repo: `platform/aws-ecs-prod/README.md` (topologia), `docs/runbooks/deploy-and-operations.md` §5, `docs/adr/0003-producao-aws-ecs.md`
