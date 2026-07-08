[← Voltar para `docs/`](../README.md)

# 🔄 Handoff Infra — novidades de CI/CD e deploy do `core-api` (2026-07-08)

|                   |                                                                                                            |
| ----------------- | ---------------------------------------------------------------------------------------------------------- |
| **Tipo**          | Handoff/changelog — o que mudou no `core-api` que a Infra precisa refletir (env, taskdefs, CI, jobs)       |
| **Origem**        | Sessão core-api 2026-07-08 (branch `go-live`) — issues #111 / #135 / #133 + toolchain                      |
| **Ação da Infra** | Aplicar os itens marcados **[deploy]** nos taskdefs/env do ECS e QA; os **[ci]** já vivem no repo core-api |

> Consolida tudo num lugar para o time de Infra. Os detalhes normativos de cada env var estão em
> [`env-and-secrets.reference.yaml`](../env-and-secrets.reference.yaml) (já atualizado).

---

## 1. Toolchain — pnpm `11.10.0` **[ci]**

`core-api` subiu de `pnpm@11.7.0` → **`11.10.0`** (maior 11.x) em 3 pontos que precisam ficar alinhados:
`package.json#packageManager`, `Dockerfile` (`ENV PNPM_VERSION=11.10.0`) e `.github/workflows/audit.yml`.
O `audit.yml` deixou de hardcodar a versão (`corepack prepare pnpm@X`) e passou a usar **`corepack enable`**
(lê o `packageManager` do `package.json`, como o `ci.yml`) — elimina o drift de versão no CI. Se algum
pipeline/imagem da Infra fixa a versão do pnpm, alinhar para `11.10.0` (ou usar `corepack enable`).

## 2. Novo workflow de CI — `integration-notifications.yml` **[ci]**

`core-api/.github/workflows/integration-notifications.yml` (US4 da #135): roda a **integração de e-mail**
com um **Mailpit efêmero** (SMTP fake, sem rede externa) em PRs que tocam `src/modules/notifications/**`,
`src/workers/email-dispatch/**` ou o runner. Sobe o serviço `mailpit` (profile `mail`, já no `compose.yaml`)
via `docker compose up --wait`. Actions pinadas por SHA (ADR-0011). O `ci.yml` segue offline (só unit).
Nada a provisionar na Infra — é CI de PR no GitHub Actions; registrado aqui para o inventário de workflows.

## 3. E-mail em produção — Amazon SES (SMTP) **[deploy]**

Confirmado: **prod envia via Amazon SES** (SMTP genérico, adapter Nodemailer — o mesmo código, só muda o
host). Taskdef/env de prod: `EMAIL_PROVIDER=smtp`, `SMTP_HOST=email-smtp.<região>.amazonaws.com`,
`SMTP_PORT=587`, `SMTP_SECURE=false`, `SMTP_USER`/`SMTP_PASS` (credenciais SMTP do SES, fora do sandbox),
`EMAIL_FROM`. DNS: SPF `include:amazonses.com` + DKIM (3 CNAMEs Easy-DKIM) + DMARC. Exemplos antigos de
`smtp.umbler.com` no repo Infra foram corrigidos para SES.

## 4. Rate-limit de e-mail anti-flood — LIGADO por padrão **[deploy]**

core-api #133: rate-limit por destinatário, **secure-by-default**. Duas env novas (ver
`env-and-secrets.reference.yaml` §2.4):

- `EMAIL_RATE_LIMIT_MAX` (default **10**) — máx. e-mails por destinatário por janela.
- `EMAIL_RATE_LIMIT_WINDOW_MS` (default **3600000** = 1h).

**Ligado mesmo sem as vars** (ausente = defaults). O deploy só **ajusta o número**; não há opt-out por env.
**Valor inválido (0/negativo/não-inteiro) FAZ O BOOT FALHAR** (fail-loud) — cuidado ao setar no taskdef.

## 5. Workers — agora são **6** (não 5) **[deploy]**

Além dos 5 conhecidos, entrou o **`payable-view-projection`** (core-api #235/#307 — read-model
`fin_payable_view` do Dashboard/Reports). Lista atual: `outbox-contracts`, `outbox-partners`,
`supplier-view-projection`, **`payable-view-projection`**, `contract-count-projection`, `email-dispatch`.
Cada um é a **mesma imagem** com `command`/env próprios (envs em `env-and-secrets.reference.yaml`).
⚠️ O `ci-cd-pipeline.md` e diagramas que dizem "5 workers" precisam ser atualizados para 6.

## 6. Jobs one-shot em produção **[deploy]**

Padrão ADR-0041 (task one-shot no ECS / `docker compose --profile jobs run --rm <job>`). Novo job
operacional pendente de execução em prod:

- **`supplier-view-backfill`** (core-api #111) — popula `fin_supplier_view` a partir dos fornecedores do
  `partners`; sem ele a listagem financeira mostra fornecedor `null`. Idempotente. Env:
  `PARTNERS_DATABASE_URL` + `FINANCIAL_DATABASE_URL`. Runbook: `core-api/handbook/runbooks/supplier-view-backfill.md`.
  Rodar **uma vez** no go-live financeiro (e após qualquer import em massa de fornecedores).

Jobs one-shot já existentes (referência): `migrate`, `contract-count-backfill`, `payable-view-backfill`.

## 7. Validação em ambiente real — método "Mac coda / x99 roda" **[dev/qa]**

Padrão validado nesta sessão para testar integração sem Docker no Mac: sobe o container (MySQL 8.4 /
Mailpit) no homelab **x99** via `ssh x99 'docker run ...'` (avulso, **sem bind-mount** — o Ubuntu Core/
docker-snap bloqueia bind-mount de `$HOME`) + **túnel SSH** (`ssh -L 3306:127.0.0.1:3306 x99`) para o
`127.0.0.1` hardcoded nos testes resolver no x99. `docker compose up` do core-api **não** sobe no x99
(bind-mounts) — usar `docker run` avulso. Útil para QA validar features contra MySQL/SMTP real.

---

## Rastreabilidade

| Item                         | core-api (branch go-live) |
| ---------------------------- | ------------------------- |
| pnpm 11.10.0                 | commit `6f648875`         |
| SES no runbook               | `ed3cda41`                |
| #111 backfill validado       | `0d0e791e` / `da43c385`   |
| #135 US4 CI Mailpit          | `fe338c47`                |
| #133 rate-limit + default ON | `5d8f5ed8` / `d5fbe98d`   |
