[← Voltar para `docs/`](../README.md)

# 🔐 Autenticação via Amazon Cognito — runbook de migração

> **Status:** 🔵 PLANEJADA — infra provisionada (User Pool + app client + SES), código do `core-api`/`web-app` pendente.  
> **Origem:** decisão de segurança de autenticação (endurecer login com MFA + Threat Protection).  
> **Depende de:** `core-api` módulo `auth` (hoje ES256/Argon2) · `web-app` (BFF) · Terraform `module_cognito` (`erp-bem-comum-terraform/modules/cognito`).  
> **Audiência:** Dev + Infra + Security.  

---

## 1. Por que isto existe

Hoje o `core-api` tem uma stack de autenticação própria e madura: Argon2id, JWT **ES256**, refresh token com rotação + detecção de reúso, lockout progressivo, anti-timing/anti-enumeração e RBAC no banco. Sólida — **mas sem um segundo fator (MFA)**, o que é o maior risco aberto num sistema que movimenta dinheiro (VAN Bradesco / CNAB).

A decisão foi tornar o **Amazon Cognito a autoridade única de autenticação**, com **identidade nativa** (sem federação Google), **MFA obrigatório via app autenticador (TOTP)** e **Threat Protection** ligado. A **autorização (RBAC) permanece 100% no `core-api`** — o Cognito só cuida de *quem é você* (authN), nunca de *o que você pode* (authZ).

---

## 2. Benefícios — e "vai ficar mais seguro mesmo?"

**Sim, fica mais seguro do que hoje** — no líquido e com a config já validada. Os ganhos concretos, sendo honesto sobre cada um:

| Ganho | Hoje | Com Cognito | Comentário honesto |
|---|---|---|---|
| **MFA (TOTP)** | ❌ não existe | ✅ obrigatório | **Maior ganho.** Fecha o buraco de account-takeover por senha vazada/roubada. |
| **Detecção de credencial comprometida** | blocklist estática | ✅ Threat Protection (corpus de breach, ao vivo) | Mais forte que a lista estática atual. |
| **Auth adaptativa / risk-based** | ❌ | ✅ (device/geo/impossible-travel) | Não dava pra construir barato no stack próprio. |
| **Manutenção de cripto** | time mantém | ✅ serviço gerenciado AWS | Tira uma classe de risco do time pequeno. |

**Ressalvas honestas (não anulam o ganho, mas fique ciente):**
- Boa parte do ganho **é o MFA** — que poderia ter sido adicionado ao stack próprio também. A diferença exclusiva do Cognito+Threat Protection é a **auth adaptativa** + breach detection gerenciados.
- Primitivos que eram nossos e fortes (**reúso de refresh, curva de lockout**) passam a ser responsabilidade do Cognito (comparáveis, gerenciados — não melhores nem piores no dia a dia).
- **A segurança agora depende de configuração correta**, não de código revisado. A config foi verificada (MFA `ON` só TOTP, Threat Protection `ENFORCED`, `PreventUserExistenceErrors ENABLED`, admin-only, sem `USER_PASSWORD_AUTH`, deletion protection).
- Defesa que **continua sendo nossa e é crítica** contra roubo de token (o medo de "IA/extensão vaza token"): o BFF mantém o token **server-side** com cookie `__Host-session` opaco. **Preservar isso.**

**Veredito:** com MFA + Threat Protection + a config validada, o sistema fica **mais seguro que o estado atual**. O teto de segurança (passwordless/passkeys) fica como evolução futura, não é escopo desta migração.

---

## 3. Arquitetura-alvo

```mermaid
flowchart LR
    U([Usuário]) -->|"1. login"| BFF["web-app (BFF)<br/>__Host-session opaco"]
    BFF -->|"2. redirect OAuth<br/>code + PKCE"| HUI["Cognito Managed Login<br/>(Hosted UI)"]
    HUI -->|"3. senha + TOTP obrigatório"| HUI
    HUI -->|"4. code → /auth/callback"| BFF
    BFF -->|"5. token exchange<br/>(client secret + PKCE)"| TOK["Cognito /oauth2/token"]
    TOK -->|"6. id/access/refresh JWT"| BFF
    BFF -->|"7. chama API com JWT"| CORE["core-api<br/>valida JWT (JWKS)"]
    CORE -->|"8. find-or-link sub↔usuário"| DB[("RBAC no banco<br/>(inalterado)")]

    classDef ext fill:#ede9fe,stroke:#7c3aed,color:#4c1d95
    class HUI,TOK ext
```

- **Cognito** = autoridade de authN. Emite os JWT.
- **`core-api`** valida o JWT do Cognito (assinatura via JWKS, `iss`, `client_id`, `token_use`) e aplica o **RBAC do próprio banco** — o modelo de permissões **não muda**.
- Vínculo identidade↔RBAC: **find-or-link por e-mail no 1º login** (JIT), feito no `core-api`. **Sem Lambda trigger.**

---

## 4. O que a infra já provisionou (🟢 confirmado via AWS CLI)

| Recurso | Configuração |
|---|---|
| User Pool | provisionado via Terraform (`erp-bem-comum-terraform/modules/cognito`) |
| App client (confidencial) | criado manualmente no Console (ver §4 nota abaixo) |
| Hosted UI domain | domínio de prefixo do Cognito, região `sa-east-1` |
| Issuer / JWKS | endpoints padrão do Cognito para o pool (`.../.well-known/jwks.json`) |
| MFA | `ON` — só **TOTP** (SMS desabilitado) |
| Threat Protection | `ENFORCED` (tier PLUS) |
| E-mail | SES `DEVELOPER` (fora do sandbox, DKIM OK) |
| Secret no Secrets Manager | **criado à mão** (não gerenciado pelo Terraform) — ver chaves em §5.1 |

> O app client foi criado **manualmente** (fora do Terraform) para o secret não trafegar pelo state. O Terraform gerencia só o User Pool (`create_app_client = false`).

---

## 5. Variáveis de ambiente (a infra define nas Task Definitions)

Nomeação no padrão `AUTH_COGNITO_*` (consistente com o prefixo `AUTH_*` já usado pelo módulo `auth` do core-api — `AUTH_JWT_PRIVATE_KEY`, `AUTH_DRIVER` etc., ver [`../env-and-secrets.reference.yaml`](../env-and-secrets.reference.yaml)). Sufixo `_URL` (não `_URI`) para URLs, seguindo a convenção de [`../secrets.md`](../secrets.md) §3.

**Critério de onde cada variável vive:** tudo que é **permanente** (não muda ao longo da operação normal, só se o app client/pool for recriado) vai **centralizado no Secrets Manager**, secreto ou não. Só o que é **transitório** — os flags de rollout, que mudam de valor a cada fase do cutover em §7 e deixam de existir depois da Fase 3 — fica como env var simples na task definition.

> ℹ️ **Nota técnica:** no ECS, o nome da chave dentro do JSON do secret e o nome da env var que o container enxerga (`process.env.<NOME>`) são configurados de forma independente no `secrets[]` da task definition (`name` = env var, `valueFrom` = `<secret-arn>:<chave-no-json>::`). Não é obrigatório que sejam idênticos — mas por clareza, mantenha-os iguais.

### 5.1. Secret único no Secrets Manager (permanente — tudo centralizado aqui)

Secret dedicado no Secrets Manager, registrado em [`../secrets.md`](../secrets.md) §2.3.1 (nome interno — ver o catálogo).

| Chave no JSON | Secreto? | Propósito |
|---|---|---|
| `AUTH_COGNITO_CLIENT_ID` | não (convive no secret por conveniência) | Client no fluxo OAuth e na validação (`client_id`/`aud`). |
| `AUTH_COGNITO_CLIENT_SECRET` | **SIM** | Autentica o client no token endpoint (`Authorization: Basic`). Único valor realmente sensível do conjunto. |
| `AUTH_COGNITO_USER_POOL_ID` | não | Identifica o pool. |
| `AUTH_COGNITO_ISSUER_URL` | não | Valida o claim `iss` (endpoint issuer do Cognito para o pool). |
| `AUTH_COGNITO_JWKS_URL` | não | Busca as chaves públicas para verificar a assinatura (`<AUTH_COGNITO_ISSUER_URL>/.well-known/jwks.json`). |
| `AUTH_COGNITO_DOMAIN` | não | Base da Hosted UI (`/oauth2/authorize`, `/oauth2/token`, `/logout`). Mantido com `https://` (mesmo estilo de `AUTH_RESET_BASE_URL`). |
| `AUTH_COGNITO_REDIRECT_URI` | não | Callback OAuth (match exato com o registrado no client). |
| `AUTH_COGNITO_LOGOUT_URI` | não | ⚠️ **Sem barra final** — match exato com o registrado no client. |
| `AUTH_COGNITO_SCOPES` | não | Scopes do authorization request (`openid email profile`). |
| `AUTH_COGNITO_REGION` | não | SDK/validação. |

> Só `AUTH_COGNITO_CLIENT_SECRET` é secreto de fato; os demais convivem no mesmo JSON porque são permanentes — não há problema nisso, é a escolha de vocês de centralizar a fonte de verdade.

### 5.2. Flags de transição (transitórios — ficam FORA do Secrets Manager)

Estes dois **não são permanentes**: mudam de valor a cada fase do plano (§7) e somem do código depois da Fase 3. Manter como env var simples direto na task definition — trocar um valor de secret cria uma nova versão a cada flip, o que não compensa para algo que vive só durante o rollout.

| Nome | Lido por | Propósito |
|---|---|---|
| `AUTH_COGNITO_ENABLED` | core-api + web-app | Liga o caminho Cognito (aceitar token do Cognito / expor login pela Hosted UI). |
| `AUTH_LEGACY_ENABLED` | core-api + web-app | Mantém o login ES256 atual ativo em paralelo. Vira `false` no **cutover** (Fase 3). |

### 5.3. Quem lê o quê, por módulo

Ambos os serviços (backend e frontend) compartilham **o mesmo secret** e, na topologia atual, a mesma execution role — não é necessário duplicar o secret nem criar policy nova, só referenciar o mesmo secret nas duas task definitions.

**Backend — `core-api`** (valida o token recebido):

| Env var | Fonte |
|---|---|
| `AUTH_COGNITO_USER_POOL_ID` | Secrets Manager |
| `AUTH_COGNITO_ISSUER_URL` | Secrets Manager |
| `AUTH_COGNITO_JWKS_URL` | Secrets Manager |
| `AUTH_COGNITO_CLIENT_ID` | Secrets Manager |
| `AUTH_COGNITO_REGION` | Secrets Manager |
| `AUTH_COGNITO_ENABLED` / `AUTH_LEGACY_ENABLED` | env simples (task definition) |

**Frontend — `web-app` (BFF)** (conduz o fluxo OAuth):

| Env var | Fonte |
|---|---|
| `AUTH_COGNITO_DOMAIN` | Secrets Manager |
| `AUTH_COGNITO_CLIENT_ID` | Secrets Manager |
| `AUTH_COGNITO_CLIENT_SECRET` | Secrets Manager |
| `AUTH_COGNITO_REDIRECT_URI` | Secrets Manager |
| `AUTH_COGNITO_LOGOUT_URI` | Secrets Manager |
| `AUTH_COGNITO_SCOPES` | Secrets Manager |
| `AUTH_COGNITO_ENABLED` / `AUTH_LEGACY_ENABLED` | env simples (task definition) |

---

## 6. O que os desenvolvedores ajustam no código

### 6.1. Backend — `core-api`

1. **Validar o JWT do Cognito.** Reescrever o `requireAuth` (`modules/auth/adapters/http/auth-hook.ts`) para aceitar o JWT do Cognito: assinatura via JWKS, `iss` = issuer, `client_id` = app client, `token_use` = `access`. Recomenda-se a lib oficial **`aws-jwt-verify`** (cache de JWKS embutido).
   - Verificação de JWT do Cognito: <https://docs.aws.amazon.com/cognito/latest/developerguide/amazon-cognito-user-pools-using-tokens-verifying-a-jwt.html>
   - Lib `aws-jwt-verify` (exemplos): <https://github.com/awslabs/aws-jwt-verify>

2. **Find-or-link `sub`↔usuário local (o ponto do RBAC — sem mudar o RBAC).** No 1º login, achar o usuário local por **e-mail** e gravar o `cognito_sub` nele (nova coluna em `auth_user`). O `authorize()` continua igual. **Não** injetar papéis no token; authZ segue server-side contra o banco.

3. **Aposentar o emissor ES256** (`AUTH_JWT_*`, token-issuer/refresh próprios) — **só no cutover** (Fase 3).

### 6.2. Frontend — `web-app` (BFF)

1. **Fluxo OAuth na Hosted UI.** Implementar `authorization code + PKCE`: redirect para `/oauth2/authorize`, tratar `/auth/callback`, trocar o code em `/oauth2/token` enviando **client secret** (`Authorization: Basic`) **+ PKCE**.
   - Authorization endpoint: <https://docs.aws.amazon.com/cognito/latest/developerguide/authorization-endpoint.html>
   - Token endpoint: <https://docs.aws.amazon.com/cognito/latest/developerguide/token-endpoint.html>
   - Logout endpoint: <https://docs.aws.amazon.com/cognito/latest/developerguide/logout-endpoint.html>

2. **MFA (TOTP).** Nenhum código de MFA no app — a Hosted UI cuida do enrollment/desafio (MFA `ON`). O dev só redireciona pra Hosted UI.

3. **Preservar o `__Host-session` opaco no BFF** (token server-side, nunca no browser) — inalterado.

Referência de integração geral (managed login / app client), comum aos dois: <https://docs.aws.amazon.com/cognito/latest/developerguide/cognito-user-pools-app-integration.html>

---

## 7. Plano de ação

> Princípio: **rodar Cognito em paralelo ao auth atual**, validar, e só então **cutover**. Cada fase tem rollback.

### Fase 0 — Pré-requisitos
- ✅ Infra: User Pool, app client, SES, secret no Secrets Manager (feito).
- Dev: código novo atrás das flags `AUTH_COGNITO_ENABLED` / `AUTH_LEGACY_ENABLED` (aditivo, não remove o legado).

### Fase 1 — Habilitar Cognito em paralelo
- Setar `AUTH_COGNITO_ENABLED=true` **e** `AUTH_LEGACY_ENABLED=true` — o `core-api` passa a **aceitar token de AMBOS** (ES256 legado **e** Cognito); o login legado continua funcionando.
- Deploy **primeiro em `qa`**.
- Provisionar 1–2 usuários de teste no Cognito (`AdminCreateUser`) e validar o fluxo ponta a ponta.
- **Rollback:** `AUTH_COGNITO_ENABLED=false` (volta ao estado atual, zero impacto).

### Fase 2 — Testar "migração" de usuários + funcionamento
> "Migração" aqui **não é senha** — é **criar os ~15 usuários no Cognito** e **vinculá-los ao RBAC existente por e-mail**. Senha não migra: cada usuário define a senha + enrola o TOTP no 1º acesso (convite por e-mail via SES).
- Provisionar os usuários reais no Cognito (`AdminCreateUser`).
- Validar em `qa` e depois em **prod com um subgrupo**: login + TOTP + reset de senha + **permissões RBAC corretas** (find-or-link) + e-mail SES chegando.
- Conferir logs de eventos de segurança do Cognito (CloudWatch).
- **Rollback:** usuários seguem logando pelo legado enquanto `AUTH_LEGACY_ENABLED=true`.

### Fase 3 — Cutover
- Comunicar a janela; garantir que todos enrolaram o TOTP.
- Setar `AUTH_LEGACY_ENABLED=false` — o legado para de aceitar login; **todos entram via Cognito**.
- Invalidar as sessões antigas (refresh tokens ES256).
- **Depois de estável:** dev remove o código do emissor ES256 e limpa o domínio de credenciais legado; infra aposenta `AUTH_JWT_*` no Secrets Manager.
- **Rollback (janela curta):** re-habilitar `AUTH_LEGACY_ENABLED=true` **antes** de remover o código legado. Depois da limpeza, o rollback deixa de ser trivial.

---

## 8. Checklist de segurança (confirmado)

- [x] MFA `ON`, só TOTP (SMS off) — 2º fator obrigatório.
- [x] Threat Protection `ENFORCED` (credencial comprometida + adaptativa).
- [x] `PreventUserExistenceErrors ENABLED` (anti-enumeração).
- [x] Sem `ALLOW_USER_PASSWORD_AUTH` (sem senha em texto no token endpoint).
- [x] Sem federação externa (só `COGNITO`).
- [x] Deletion protection `ACTIVE`.
- [x] SES fora do sandbox, DKIM OK, região suportada (São Paulo, in-region).
- [x] Secret do client registrado em [`secrets.md`](../secrets.md) §2.3.1.
- [ ] `__Host-session` opaco preservado no BFF (garantir no code review).

---

## 9. Referências

- [`topology.md`](../topology.md) — onde o `core-api`/BFF se encaixam.
- [`secrets.md`](../secrets.md) · [`env-and-secrets.reference.yaml`](../env-and-secrets.reference.yaml) — catálogo de secrets/env.
- Terraform: `erp-bem-comum-terraform/modules/cognito` + chamada em `prd/main.tf`.
- Cognito — visão geral: <https://docs.aws.amazon.com/cognito/latest/developerguide/what-is-amazon-cognito.html>
- Cognito — verificação de JWT: <https://docs.aws.amazon.com/cognito/latest/developerguide/amazon-cognito-user-pools-using-tokens-verifying-a-jwt.html>
- Cognito — endpoints OAuth (authorize/token/logout): <https://docs.aws.amazon.com/cognito/latest/developerguide/cognito-userpools-server-contract-reference.html>
- Threat Protection: <https://docs.aws.amazon.com/cognito/latest/developerguide/cognito-user-pool-settings-threat-protection.html>

---

## 10. Mudanças neste documento

Segue a governança de [`../README.md`](../README.md): PR em `docs/` com **1 dev sênior + 1 do time de infra**. Atualizar o **Status** (🔵→🟢) conforme cada fase for validada em prod.
