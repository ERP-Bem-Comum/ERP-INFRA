[← Voltar para `docs/`](README.md)

# 🔐 Catálogo de Secrets

> ✅ **Fonte de verdade (verificada no código): [`env-and-secrets.reference.yaml`](env-and-secrets.reference.yaml)** —
> catálogo COMPLETO de TODAS as env vars e secrets do **frontend (web-app)** e do **backend (core-api)**,
> extraído do código real (`web-app@develop` + `core-api@dev`), com obrigatoriedade/formato/secret/quem-lê +
> checklist de subida e armadilhas. **Esta página (markdown) é um resumo e tem partes legadas** (ex.: cita
> Bradesco/OIDC/Postgres/`JWT_SIGNING_KEY` que **não existem** no código) — em caso de divergência, vale o YAML.

> **Status:** 🔵 PLANEJADA — sincronizada com [handbook infrastructure/03-secrets-catalog.md](https://github.com/ERP-Bem-Comum). Time de Infra: atualize quando os slots forem provisionados no Secrets Manager.

> ⚠️ **Este arquivo lista NOMES e PROPÓSITOS de secrets, NUNCA valores.** Qualquer PR contendo valor real é bloqueado pelo secret scanning da org.

---

## 1. Ferramenta de Secrets Manager

🔵 **A definir** pelo time de infra. Candidatas:

- AWS Secrets Manager
- Google Secret Manager
- HashiCorp Vault
- Doppler (SaaS)

Critério para escolha: integração com o cloud provider escolhido + suporte a rotação automática + audit log + custo.

---

## 2. Slots por categoria

### 2.1. Banco de dados

| Nome do slot | Propósito | Quem lê | Rotação |
|---|---|---|---|
| `DATABASE_URL_LEGACY` | Conexão ao database `legacy` (user `legacy_loader`) — usada **só** pelo job de importação do ERP antigo, não há serviço em runtime | job de importação | trimestral |
| `DATABASE_URL_CORE` | Conexão `core-api` ao database `core` (user `core_app`) | `core-api` | trimestral |
| `DATABASE_URL_READONLY` | Conexão read-only (user `readonly_bi`) para BI/analytics | BI / ferramentas analytics | semestral |

Formato esperado: `mysql://user:password@host:3306/database?ssl-mode=REQUIRED`

### 2.2. Integração Bradesco

| Nome do slot | Propósito | Quem lê | Rotação |
|---|---|---|---|
| `BRADESCO_API_KEY` | Chave de API | `core-api` | conforme banco exigir |
| `BRADESCO_API_SECRET` | Secret correspondente | `core-api` | conforme banco exigir |
| `BRADESCO_CERT_PEM` | Certificado cliente para mTLS | `core-api` | conforme validade (anual) |
| `BRADESCO_CERT_KEY` | Chave privada do certificado | `core-api` | conforme validade |
| `BRADESCO_VAN_HOST` | Host(s) da VAN para egress | `core-api` | quando banco trocar |
| `BRADESCO_BENEFICIARIO_CONFIG` | Configuração do beneficiário (agência, conta, convênio) | `core-api` | quando trocar |

### 2.3. Autenticação e sessão

| Nome do slot | Propósito | Quem lê | Rotação |
|---|---|---|---|
| `JWT_SIGNING_KEY` | Chave para assinar JWTs | `web-app` (BFF) · `core-api` | trimestral |
| `SESSION_SECRET` | Chave para HMAC de sessões | `web-app` (BFF) | trimestral |
| `OIDC_CLIENT_ID` | Cliente OIDC (Zitadel ou equivalente) | `web-app` (BFF) | conforme IdP |
| `OIDC_CLIENT_SECRET` | Secret correspondente | `web-app` (BFF) | trimestral |

### 2.3.1. Autenticação — Amazon Cognito (🔵 planejado)

> Substitui, quando o cutover for concluído, os slots legados `JWT_SIGNING_KEY`/`SESSION_SECRET`/`OIDC_CLIENT_ID`/`OIDC_CLIENT_SECRET` de §2.3 (aqueles nunca existiram no código real — ver runbook). Fonte de verdade e plano completo: [`runbooks/cognito-auth.md`](runbooks/cognito-auth.md).
>
> **Critério de centralização:** tudo que é permanente (só muda se o app client/pool for recriado) vive num único secret, secreto ou não. Só os dois flags de rollout — transitórios por definição — ficam fora, como env var simples na task definition.

**Secret único no Secrets Manager** (criado manualmente, não pelo Terraform):

| Nome do slot | Propósito | Quem lê |
|---|---|---|
| `AUTH_COGNITO_CLIENT_ID` | ID do app client Cognito | `web-app` (BFF) · `core-api` |
| `AUTH_COGNITO_CLIENT_SECRET` | Secret do app client (único item realmente sensível do conjunto) | `web-app` (BFF) |
| `AUTH_COGNITO_USER_POOL_ID` | ID do User Pool | `core-api` |
| `AUTH_COGNITO_ISSUER_URL` | Issuer para validar `iss` do JWT | `core-api` |
| `AUTH_COGNITO_JWKS_URL` | Endpoint JWKS (verificação de assinatura) | `core-api` |
| `AUTH_COGNITO_DOMAIN` | Base da Hosted UI | `web-app` (BFF) |
| `AUTH_COGNITO_REDIRECT_URI` | Callback OAuth | `web-app` (BFF) |
| `AUTH_COGNITO_LOGOUT_URI` | URL de logout (sem barra final) | `web-app` (BFF) |
| `AUTH_COGNITO_SCOPES` | Scopes do authorization request | `web-app` (BFF) |
| `AUTH_COGNITO_REGION` | Região do pool | `core-api` |

**Fora do secret — plain env na task definition (transitório, só durante o rollout):**

| Nome do slot | Propósito | Quem lê |
|---|---|---|
| `AUTH_COGNITO_ENABLED` | Liga o caminho Cognito em paralelo ao legado | `web-app` + `core-api` |
| `AUTH_LEGACY_ENABLED` | Mantém o login ES256 ativo; `false` no cutover | `web-app` + `core-api` |

> App client criado **manualmente** no Console (não pelo Terraform) — o secret não deve tocar o state. User Pool gerenciado por Terraform. Backend e frontend compartilham o mesmo secret e a mesma execution role.

### 2.4. Integrações externas (futuras)

| Nome do slot | Propósito | Quem lê | Rotação |
|---|---|---|---|
| `OCR_PROVIDER_KEY` | Chave do provedor OCR | `core-api` | quando contratado |

### 2.5. CI / Deploy (secrets de pipeline — GitHub Actions, NÃO o Secrets Manager de runtime)

| Nome do slot | Propósito | Onde | Rotação |
|---|---|---|---|
| `TS_OAUTH_CLIENT_ID` | Tailscale OAuth client — o deploy de QA entra no tailnet (web-app `deploy-qa.yml`) | GitHub Secrets (repo web-app) | conforme política |
| `TS_OAUTH_SECRET` | Secret do OAuth client (escopo auth-keys + `tag:ci`) | GitHub Secrets (repo web-app) | conforme política |

> **Sem chave SSH longeva** (web-app ADR-0018): o deploy de QA usa **Tailscale SSH** (identidade via ACL
> `tag:ci` → `ubuntu@erp-bem-comum-qa`). A **prod em AWS ECS** ([ADR-0003](adr/0003-producao-aws-ecs.md))
> usa **CodePipeline → CodeBuild → CodeDeploy** com papéis IAM — sem chave SSH nem secret longevo de deploy
> no repo; os segredos de runtime ficam no **Secrets Manager** e o e-mail usa **Amazon SES (SMTP)**. O
> baseline econômico single-node em Lightsail (ADR-0002) foi descartado.

---

## 3. Convenções de nomeação

- **Nomes em UPPER_SNAKE_CASE**
- **Prefixo por domínio**: `DATABASE_*`, `BRADESCO_*`, `OCR_*`, etc.
- **Sufixo por papel**: `_KEY`, `_SECRET`, `_TOKEN`, `_URL`, `_HOST`
- **Mesmo nome em todos os ambientes** (dev/staging/prod) — só o VALOR varia. Isso simplifica o código: `process.env.DATABASE_URL_CORE` funciona igual em qualquer lugar.

---

## 4. Por ambiente

| Slot | dev | staging | prod |
|---|---|---|---|
| `DATABASE_URL_*` | local Docker | managed staging | managed prod |
| `BRADESCO_*` | **sandbox/teste do banco** | **sandbox/teste do banco** | **produção do banco** |
| `JWT_SIGNING_KEY` | ephemeral | dedicado | dedicado, rotacionado |
| Demais | dedicado por ambiente | dedicado por ambiente | dedicado por ambiente |

> ⚠️ **Nunca usar secrets de prod em dev ou staging.** Auditoria depende dessa separação.

---

## 5. Como secrets chegam aos serviços

```mermaid
flowchart LR
    SM["🔐 Secrets Manager<br/>(escolha do infra)"] -->|"fetch on startup<br/>via IAM/service account"| WEB
    SM --> CORE
    SM -.->|"só durante a importação"| MIG

    WEB["web-app / BFF<br/>(env vars em runtime)"]
    CORE["core-api<br/>(env vars em runtime)"]
    MIG["job de importação<br/>(DATABASE_URL_LEGACY)"]

    classDef sm fill:#fde68a,stroke:#d97706,color:#78350f
    classDef svc fill:#dcfce7,stroke:#16a34a,color:#14532d
    classDef batch fill:#ede9fe,stroke:#7c3aed,color:#4c1d95
    class SM sm
    class WEB,CORE svc
    class MIG batch
```

Padrões aceitáveis:

- **Injeção em env vars no startup** via plugin do orquestrador (k8s External Secrets, ECS Task Definitions com Secrets Manager, etc.)
- **Sidecar de mount** (k8s CSI driver)
- **SDK em runtime** (último recurso — adiciona complexidade no app)

Padrões **proibidos**:

- ❌ Secrets no Docker image
- ❌ Secrets em variáveis do GitHub Actions sem proteção
- ❌ Secrets em arquivos commitados (mesmo `.env`)

---

## 6. Rotação

| Tipo | Frequência mínima | Em caso de comprometimento |
|---|---|---|
| Senhas de DB | Trimestral | Imediata |
| JWT signing keys | Trimestral | Imediata + invalidação de sessões |
| Bradesco | Conforme contrato | Conforme contrato + comunicação ao banco |
| Certificados | Conforme validade | Imediata |
| OIDC client secrets | Trimestral | Imediata |

Procedimento de rotação detalhado: 🔵 a definir pela infra + security.

---

## 7. Para o dev local

Veja [`../local/.env.example`](../local/.env.example) — todos os slots têm um valor de exemplo seguro para desenvolvimento local. **Nenhum valor de exemplo é compatível com qualquer ambiente real**, por design.

---

## 8. Referências

- [`topology.md`](topology.md) — onde cada secret é consumido
- [`environments.md`](environments.md) — separação entre ambientes
- Handbook `infrastructure/03-secrets-catalog.md` — fonte canônica
- [`../platform/README.md`](../platform/README.md) — IaC do Secrets Manager (a preencher)
