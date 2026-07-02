# De-para — módulo `financial`

> Status: 🟠 **PLANEJADO** / 🟡 **BLOQUEADO** — proposta de encaixe (estudo de domínio 2026-07-01).
> Nenhuma esteira construída ainda. O módulo `financial` é **exclusivamente Contas a Pagar** (saída de
> dinheiro): a raiz é o **Document** (fato gerador fiscal) que gera **Payables** (títulos). O favorecido
> mora em `partners` (só uma ref aqui).
>
> ⚠️ Este de-para **pode mudar** conforme as decisões da banca/P.O. (ver "Dúvidas" ao fim).

## Quadro do módulo

| Tabela legada | Encaixe no destino | Status | Nota-chave |
|---|---|---|---|
| `payables` | `fin_documents` + `fin_payables` (Parent) + `fin_retentions` | 🟠 EM-OBRAS | `taxValue` é soma sem tipo → sem split, quarentena |
| `installments` | `fin_payables` (os títulos com vencimento) | 🟠 EM-OBRAS | parcelamento (>1 parcela) não existe no destino |
| `approvals` | `fin_documents.approved_by/at` + `fin_document_timeline` | 🟢 estado final PRONTO | histórico de tentativas = dúvida; `password` descartado |
| `bank-reconciliation` | `fin_reconciliations` + `fin_reconciliation_items` | 🟠 EM-OBRAS | autor da conciliação não existe no legado |
| `bank-record-api` | `fin_statement_transactions` | 🟠 EM-OBRAS | falta o "envelope" de extrato (arquivo/período) |
| `categorization` | refs inline em `fin_documents` (`category_ref`, `cost_center_ref`…) | 🟠 EM-OBRAS | hierarquia 3-níveis → 2-níveis |
| `accounts` | ~ `fin_cedente_accounts` (só a identidade bancária) | 🔴 GAP | não há "Conta com saldo"; saldos são derivados |
| `receivables` | — | 🟢 **NÃO MIGRA (arquivar)** | core-api é só a-pagar; **decisão: arquivar** |
| `creditCard` | — | 🟢 **NÃO MIGRA (arquivar)** | não há domínio de cartão; **decisão: arquivar** |
| `cardMovimentation` | — | 🟢 **NÃO MIGRA (arquivar)** | idem; **decisão: arquivar** |

---

## `payables` → `fin_documents` + `fin_payables` + `fin_retentions`  (🟠 EM-OBRAS)

Uma linha legada = **dois conceitos** no destino: o **Document** (cabeçalho fiscal) e o **título Pai** (`fin_payables`). O Document recalcula `net_value = bruto + juros + multa − descontos − retenções`, **estritamente > 0**.

| Coluna legada | Campo destino | Transformação |
|---|---|---|
| `id` | *(UUID)* + `legacy_id` | etiqueta |
| `identifierCode` | `fin_documents.document_number` | direto |
| `debtorType` (FORNECEDOR…) | `fin_documents.payee_kind` | PT → `supplier\|financier\|act\|collaborator` |
| `supplierId` / `collaboratorId` | `fin_documents.supplier_ref` (+ `payee_kind`) | int → UUID via `legacy_id` de partners |
| `payableStatus` (PT) | `fin_documents.status` | PT → EN (`Draft/Open/Approved/…`) — **de-para a confirmar** |
| `totalValue` (float) | `fin_documents.gross_value` | float → **centavos** |
| `liquidValue` (float) | `fin_payables.value` (Parent) | float → centavos; validar `net > 0` |
| `taxValue` (float) | `fin_retentions` + `fin_payables` (Child) | ⚠️ **soma sem tipo** → destino exige ISS/IRRF/INSS/CSRF; sem breakdown = **quarentena** |
| `paymentMethod` / `paymentType` | `fin_documents.payment_method` | PT → union; ⚠️ dois campos legados, um destino (dúvida) |
| `barcode` | `fin_documents.payment_detail` | texto |
| `docType` | `fin_documents.type` | PT → union (NFS-e/DANFE/RPA/…) |
| `accountId` | `fin_documents.debit_account_ref` | int → UUID via `accounts` — **bloqueado pelo GAP de accounts** |
| `contractId` | `fin_documents.contract_ref` | int → UUID via contracts |
| `dueDate` | `fin_payables.due_date` | timestamp → date |
| `paymentDate` | `fin_payables.paid_at` | timestamp → date |
| `competence_date` | `fin_documents.competencia` | date → `'YYYY-MM'` |
| `recurrent` + `recurenceData*` (5) | ❌ **sem destino** | recorrência não modelada → **dúvida/perde** |
| `lastAditiveId` | ❌ sem destino | aditivo vive em contracts |

## `installments` → `fin_payables`  (🟠 EM-OBRAS + dúvida)

No legado, é `installments` que carrega os vencimentos reais. Mapeia melhor para `fin_payables` que a própria `payables`.
- `type=LIQUIDO` (1 parcela) → `fin_payables` **Parent** (encaixe limpo).
- parcela de imposto (via `relatedLiquidInstallmentId`) → **Child** + `retention_type`.
- **`totalInstallments > 1` (parcelamento) → sem destino** — o título novo é único. **Dúvida:** modelar parcela ou virar N títulos?

## `approvals` → `fin_documents.approved_by/at` (+ timeline)  (🟢 estado final PRONTO)

| Coluna legada | Campo destino | Transformação |
|---|---|---|
| `payableId` | `fin_documents.id` | int → UUID |
| `userId`/`collaboratorId` | `approved_by` | int → UUID (aprovador efetivo) |
| `approved=1` + data | `approved_at` + status `Approved` + marco na timeline | |
| `password` | ❌ **descartado** | segredo — nunca migrar |
| tentativas `approved=0` | ❌ sem destino direto | só o estado final é guardado — **dúvida:** virar marcos de timeline? |

## `bank-record-api` → `fin_statement_transactions` · `bank-reconciliation` → `fin_reconciliations` · `categorization` → refs inline
(🟠 EM-OBRAS — detalhe campo-a-campo no estudo; encaixe resumido no quadro acima. Bloqueados por trabalho ativo de conciliação e pelo GAP de `accounts`.)

---

## 🔴 `accounts` — GAP (sem "Conta com saldo")
Só existe `fin_cedente_accounts` (conta-débito de saída, **sem saldo vivo** — o saldo é derivado em leitura). A conta legada é genérica (entrada+saída) e guarda `balance`/`systemBalance`. Encaixe parcial (só identidade bancária: banco/agência/conta/dígito → semeia cedente); `balance`/`systemBalance`/`lastReconciliation`/`apiAccountId` **sem destino**.

---

## Dúvidas que travam este módulo (banca/P.O.)
1. **`accounts`:** modelar "Conta" nova? Saldos migram (congelados numa data de corte) ou recalculam do zero via extratos?
2. **`payables.taxValue`:** há fonte para o split ISS/IRRF/INSS/CSRF, ou migra como retenção genérica? (senão, quarentena em massa)
3. **Parcelamento:** o modelo ganha "parcela" ou cada parcela vira título independente?
4. **De-para PT→EN** dos status/tipos (`payableStatus`, `docType`, `paymentMethod`): preciso das tabelas oficiais.
5. **`approvals`:** histórico de tentativas vira marcos de timeline ou descarta?
