# De-para — módulo `partners`

> Status: ✅ **4 IMPLEMENTADOS** (`PARTNERS-ETL-BOOTSTRAP` + `AUTH-ETL-USER-PROVISIONING`) · 🟢 **3 NÃO MIGRAM**.
> Esteiras: `scripts/etl/mappers/{financier,supplier,collaborator,user}.mapper.ts`.
> Rastreio por registro: `legacy_id` em `par_financiers`, `par_suppliers`, `par_collaborators`, `par_user_profiles`, `auth_user`.

---

## ✅ `financiers` (legado) → `par_financiers`

| Coluna legada | Campo destino | Transformação |
|---|---|---|
| `id` | *(UUID)* + `legacy_id` | número antigo → etiqueta |
| `name`, `corporateName`, `legalRepresentative`, `telephone`, `address` | idem | obrigatórios (vazio → quarentena `RequiredFieldMissing`) |
| `cnpj` | `cnpj` | validado pelo VO Cnpj → inválido = quarentena `CnpjInvalid` |
| `active` | `status` (+ `deactivated_at`) | `0` → Inactive, `deactivated_at` = `updatedAt` |
| — | `bank_account`, `pix_key` | `null` (financiador legado não tem dados de pagamento) |

## ✅ `suppliers` (legado) → `par_suppliers`

| Coluna legada | Campo destino | Transformação |
|---|---|---|
| `id` | *(UUID)* + `legacy_id` | número antigo → etiqueta |
| `name`, `corporateName`, `fantasyName` | idem | obrigatórios |
| `email` | `email` | validado → inválido = quarentena `EmailInvalid` |
| `cnpj` | `cnpj` | VO Cnpj → quarentena `CnpjInvalid` |
| `serviceCategory` | `service_category` | enum traduzido → desconhecido = quarentena `EnumUnknown` |
| `bancaryInfoBank/Agency/Accountnumber/Dv` | `bank_account_*` | montado no VO BankAccount (agência malformada → quarentena) |
| `pixInfoKeyType` + `pixInfoKey` | `pix_key_*` | **tradução de vocabulário** (`CNPJ/CPF/EMAIL/CELLPHONE/ALEATORY_KEY` → `cnpj/cpf/email/phone/random-key`) |
| `active` | `status` (+ `deactivated_at`) | igual financiers |
| — | `service_rating`, `rating_comment` | `null` (nativos do novo, sem origem) |
| **regra** | — | **sem nenhum destino de pagamento (banco nem pix) → quarentena** (`payment_target`) |

## ✅ `collaborators` (legado) → `par_collaborators`

| Coluna legada | Campo destino | Transformação |
|---|---|---|
| `id` | *(UUID)* + `legacy_id` | número antigo → etiqueta |
| `name`, `email`, `cpf` | idem | obrigatórios (`cpf` via VO → `CpfInvalid`; `email` → `EmailInvalid`) |
| `occupationArea`, `employmentRelationship` | idem | enum traduzido → `EnumUnknown` |
| `role` | `role` | obrigatório — NULL no legado → quarentena `RequiredFieldMissing/role` (decisão: não fabricar) |
| `status` | `registration_status` | `PRE_CADASTRO`→`PreRegistration`, `CADASTRO_COMPLETO`→`Complete` |
| `genderIdentity`, `race`, `education`, `foodCategory` | idem | opcionais; null passa, inválido → `EnumUnknown` |
| `biography`, `telephone` | idem | limite de tamanho (2000 / 30) — estoura → quarentena `Overflow` (nunca trunca) |
| `active` (+ `disableBy`) | `active` (+ `deactivated_at`, `disable_reason`) | `0` sem motivo → backfill `LEGACY_MIGRATION` (marca de proveniência) |
| `experienceInThePublicSector` | boolean | `1`→true, senão null |
| *(~20 campos nativos do novo)* | — | `null` (sem origem no legado) |

## ✅ `users` (legado) → `auth_user` **+** `par_user_profiles`

O usuário alimenta **dois destinos**: identidade/login (`auth_user`) e perfil (`par_user_profiles`).

| Coluna legada | Campo destino | Transformação |
|---|---|---|
| `id` | `legacy_id` (nos dois) | etiqueta |
| `email` | `auth_user.email` | validado → `EmailInvalid` |
| `name`, `cpf`, `telephone` | `par_user_profiles.*` | `cpf` via VO |
| `imageUrl` | `avatar_url` | direto |
| `collaboratorId` | ligação ao colaborador | resolvido via `legacy_id` de `par_collaborators`; se aponta a colaborador não migrado → quarentena (órfão) |
| `massApprovalPermission` | papel `etl:mass-approver` | `1` → concede permissão `contract:mass-approve` |
| `password` | ❌ **nunca lido** | usuário migra **sem senha utilizável**; reset é fluxo próprio (segurança). |

---

## 🟢 NÃO MIGRAM (decisão consciente)

| Tabela legada | Decisão | Por quê |
|---|---|---|
| `partner_states` | **seed**, não ETL | As 27 UFs de parceria são semeadas por código (`scripts/seed/partners.ts`); o dado é catálogo fixo, não histórico. (decisão D7) |
| `partner_municipalities` | **seed**, não ETL | Idem — catálogo IBGE semeado, não migrado. (D7) |
| `collaborator_history` | **arquivar** (`.jsonl`) | Auditoria de colaborador vai para cold-storage (`scripts/etl/archive/`), não para tabela viva. A tabela de destino `par_collaborator_history` existe para eventos *going-forward*. (decisão D11 — reversível se a P.O. pedir) |

> **Se reverter D11** (migrar `collaborator_history` de verdade): exige *unpivot* — cada linha legada (que
> guarda pares "antes/depois" de vários campos) vira **N linhas** em `par_collaborator_history` (uma por
> campo alterado). A `remuneration` (decimal) viraria texto de auditoria (perde o tipo Money). Decisão da P.O.
