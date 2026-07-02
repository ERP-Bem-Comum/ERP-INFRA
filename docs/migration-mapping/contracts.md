# De-para — módulo `contracts`

> Status: 🟠 **PLANEJADO** — proposta de encaixe (estudo de domínio 2026-07-01).
> Bom achado: o **driver MySQL de contracts ESTÁ ativo** (o comentário "não wired" no schema está obsoleto;
> ticket `CTR-DB-DRIVER-MYSQL` fechado). Já existe um import de **Contrato-Mãe** (`import-contracts.ts`, D1)
> para reaproveitar. Falta: coluna `legacy_id` em `ctr_contracts`/`ctr_documents`, o mapper legado→novo, e as
> decisões abaixo.

## Quadro do módulo

| Tabela legada | Encaixe no destino | Status | Nota-chave |
|---|---|---|---|
| `contracts` (pai) | `ctr_contracts` (agregado Contract) | 🟠 EM-OBRAS | driver ativo; falta `legacy_id` + mapper |
| `contracts` (com `parentId`) | `ctr_amendments` + junção de homologados | 🟠 dúvida | aditivo = **delta**, não valor absoluto (inverter a matemática) |
| `files` (ramo contrato) | `ctr_documents` | 🟠 dúvida | URL não traz hash/tamanho/tipo → viola integridade |
| `files` (ramo pagável) | — | 🔴 GAP | não há tabela de anexo no financeiro |
| `history` | eventos going-forward (`ctr_outbox`) | 🟢 **NÃO MIGRA (arquivar)** | injetar histórico no outbox corromperia projeções |

---

## `contracts` (pai, `parentId IS NULL`) → `ctr_contracts`  (🟠 EM-OBRAS)

| Coluna legada | Campo destino | Transformação |
|---|---|---|
| `id` | *(UUID)* + `legacy_id` | etiqueta (⚠️ coluna `legacy_id` **ainda não existe** em `ctr_contracts`) |
| `contractCode` | `sequential_number` | ⚠️ largura menor (16<30) pode truncar — dúvida |
| `contractType` + `contractModel` | `classification` (`CT`/`OS`) / `categorizacao` | de-para de vocabulário |
| `contractStatus` (PT) | `status` (`Pending/Active/Expired/…`) | PT → EN — de-para a confirmar |
| `object` | `objective` | direto (alargamento OK) |
| — *(sem origem)* | `title` **NOT NULL** | ⚠️ **sem origem no legado** → derivar (`contractCode`+`object`) ou capturar? Dúvida |
| `totalValue` (float) | `original_value_cents` | float → **centavos** |
| `contractPeriodStart/End` + `isIndefinite` | `original_period_*` (VO Period) | `isIndefinite=1` → período indefinido; senão fixo. `end<start` → quarentena |
| `supplierId`/`financierId`/`collaboratorId` | `contractor_type` + `contractor_id` | o ÚNICO preenchido define o tipo; int → UUID via `legacy_id` de partners (**PRONTO**) |
| `programId` | `program_id` (ref leve) | int → UUID via programs (**PRONTO**) |
| `budgetPlanId` | `budget_plan_id` (ref leve) | int → UUID via budget — **GAP** (pode ficar null) |
| `signedContractUrl`/`settleTermUrl`/… | linhas em `ctr_documents` | mesmo problema de `files` (URL sem integridade) |
| `pixInfo*`/`bancaryInfo*` | ❌ **muda de dono** | no modelo novo, banco/PIX vivem no **contratado** (`par_*`), não no contrato → dúvida de colisão |
| `agreement` (convênio) | ❌ sem campo claro | dúvida |

## `contracts` (com `parentId`) → `ctr_amendments`  (🟠 dúvida forte)
No legado, aditivo = linha-filha com `totalValue`/período **absolutos**. No novo, `Amendment` guarda **delta**
(`ValueIncrease`/`PeriodExtension`…). A migração precisa **reconstruir o delta** (`filho − pai`). Se não for
reconstruível → importar como `Misc` (preserva a existência, perde o efeito no valor vigente) ou quarentena.
Decisão de banca (Inquiry-0014, Q3): bootstrap one-shot (mãe + aditivos sintéticos) vs. legado read-only.

## `files` → `ctr_documents` (ramo contrato)  (🟠 dúvida)
O legado tem só uma **URL**; `ctr_documents` exige `hash_sha256`/`size_bytes`/`mime_type`/`bucket`/`storage_key`.
Três saídas: **(a) metadado-only** (viola invariantes → quarentena em massa), **(b) re-upload real** no S3 (correto, mas
pesado — exige acesso ao storage legado), **(c) descarte** (legado read-only). **Ramo pagável/recebível: GAP** (não há
tabela de anexo no financeiro).

---

## 🟢 `history` → arquivar (`.jsonl`)
Log de ações em contrato (só `actionType`+quem+quando, sem payload). Não pode ser reinjetado nos eventos novos
(corromperia projeções/idempotência). Vai para cold-storage, como `collaborator_history` (padrão D11).

## Dúvidas que travam este módulo (banca/P.O.)
1. **Aditivos:** bootstrap one-shot (delta reconstruído) ou legado read-only? (Inquiry-0014 Q3)
2. **`title`:** derivar de `contractCode`+`object` ou capturar manualmente?
3. **Banco/PIX do contrato:** migram para o contratado — como resolver colisão (mesmo contratado, contratos com dados diferentes)?
4. **`files`:** descarte, metadado-only, ou re-upload real no S3?
5. **Infra:** adicionar `legacy_id` a `ctr_contracts`/`ctr_documents` (não existe hoje) — pré-requisito de idempotência.
