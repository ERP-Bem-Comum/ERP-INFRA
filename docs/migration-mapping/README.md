# Catálogo de mapeamento de migração (de-para legado → core-api)

> A **planta da migração**: para cada tabela do banco legado, registra **para onde cada coluna vai** no
> modelo novo e **como o dado foi transformado**. É a memória viva da migração — abra aqui para responder
> *"esse dado X do banco antigo, foi parar onde no novo?"*.
>
> Um documento por módulo de destino. Pareia com o runbook operacional [`runbooks/dump-migration.md`](../runbooks/dump-migration.md).

## Como rastrear um dado (os 2 níveis)

**Nível 1 — por registro (a etiqueta `legacy_id`).** Cada linha migrada carrega o número (PK `int`) que tinha
no legado. Consulta nos dois sentidos:
- *"O programa nº 5 do legado virou o quê?"* → `SELECT * FROM prg_programs WHERE legacy_id = 5`
- *"Esse registro novo veio de onde?"* → basta ler o `legacy_id` dele.
- Também é o que garante **idempotência**: rodar a migração 2× não duplica (INSERT só se o `legacy_id` ainda não existe; nunca UPDATE).

**Nível 2 — por campo (este catálogo).** As tabelas de-para abaixo dizem, coluna a coluna, o destino e a
transformação. A versão **executável** do mesmo de-para é o *mapper* no código (`scripts/etl/mappers/*.mapper.ts`).
Catálogo e mapper devem ficar em sincronia.

## Legenda de status

| Status | Significado |
|---|---|
| ✅ **IMPLEMENTADO** | esteira existe, verde e rastreável (`legacy_id` + mapper + testes) |
| 🟠 **PLANEJADO** | encaixe semântico estudado, mas a esteira ainda não foi construída (pode depender de decisão/destravamento) |
| 🟡 **BLOQUEADO** | destino em obras ou não existe ainda — aguarda trabalho de outra frente |
| 🟢 **NÃO MIGRA** | decisão consciente (infra efêmera, seed, ou arquivar) — sem perda de informação de negócio |

## Índice por módulo

| Módulo destino | Documento | Tabelas legadas cobertas | Status geral |
|---|---|---|---|
| programs | [programs.md](programs.md) | `programs` | ✅ IMPLEMENTADO |
| partners | [partners.md](partners.md) | `suppliers`, `financiers`, `collaborators`, `users`, `partner_states`, `partner_municipalities`, `collaborator_history` | ✅ 4 migrados · 🟢 3 não-migram |
| financial | [financial.md](financial.md) | `payables`, `installments`, `approvals`, `bank-*`, `categorization`, `accounts`, `receivables`, `creditCard`, `cardMovimentation` | 🟠🟡 planejado/bloqueado · 3 arquivar |
| contracts | [contracts.md](contracts.md) | `contracts`, `files`, `history` | 🟠 planejado · history arquiva |
| budget | [budget.md](budget.md) | `budget_plans`, `budgets`, `budget_results`, `cost_centers`(+cat/subcat), `share_budget_plans` | 🟡 bloqueado (módulo bdg_* não existe) |
| — (infra) | — | `migrations`, `query-result-cache`, `token`, `forgot_password` | 🟢 NÃO MIGRA (efêmero/infra) |

## Convenções de transformação (comuns a todos)

- **PK `int` → UUID**: o número antigo não vira a chave; gera-se um código UUID novo e guarda-se o número antigo em `legacy_id`.
- **Dinheiro**: legado usa `float`/`double`/`decimal` → destino usa **inteiro em centavos** (`bigint`). Valor que estoura o limite seguro → quarentena.
- **Datas**: `datetime`/`timestamp` do legado → `datetime(ms)` ou `date` (data-calendário). Data-zero (`0000-00-00`) → quarentena.
- **Enums** (texto fixo): `ENUM` nativo do legado → `varchar` + regra CHECK; o vocabulário PT do legado é traduzido para o vocabulário EN do domínio.
- **Ligações entre tabelas** (FK `int`→`int`): resolvidas pelo `legacy_id` da tabela-alvo (ex.: um contrato que apontava para o fornecedor nº 3 passa a apontar para o código UUID daquele fornecedor).
- **Validação estrita**: todo registro é reconstruído pelos **construtores de domínio** (as regras de negócio). Dado que fere uma regra → **quarentena**, nunca entra corrompido.
