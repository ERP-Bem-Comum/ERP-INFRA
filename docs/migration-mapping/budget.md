# De-para — módulo `budget` (orçamento)

> Status: 🟡 **BLOQUEADO** — o módulo de orçamento (`bdg_*`) **ainda não existe** em `src/`. Está planejado em
> 6 tickets `BDG-*` (escopados, mas travados até o go-live financeiro). O schema de destino **está sendo
> desenhado agora** — não há onde encaixar os dados até essas fatias fecharem.
>
> ⚠️ Esta é a **última onda** da migração. O de-para abaixo é provisório e vai se firmar quando os `BDG-*` definirem o schema.

## Quadro do módulo

| Tabela legada | Encaixe futuro (ticket) | Status | Nota-chave |
|---|---|---|---|
| `budget_plans` | `BudgetPlan` (#315 cabeçalho + #318 linhagem) | 🟡 BLOQUEADO | `parentId`/`mpath` = hierarquia de versões |
| `budgets` | `Budget` por Rede (#317) | 🟡 BLOQUEADO | `valueInCents` já é centavos ✅ |
| `budget_results` | `BudgetResult` + 4 modelos de cálculo (#317) | 🟡 BLOQUEADO + dúvida | contém **`data json`** (proibido) → decompor |
| `cost_centers` | raiz da árvore de custos (#316) | 🟡 BLOQUEADO | por-plano ≠ `fin_cost_centers` (global) |
| `cost_centers_categories` | nível Categoria (#316) | 🟡 BLOQUEADO | |
| `cost_centers_sub_categories` | folha `launchType` (#316↔#317) | 🟡 BLOQUEADO | `releaseType` (IPCA/CAED/…) = discriminador do cálculo |
| `share_budget_plans` | compartilhamento externo (#320, DEFERRED) | 🟢 **NÃO MIGRA (descarte)** | senha em texto + lista CSV — inseguro |

## Transformações que já se sabe necessárias
- **`id int → UUID`** em todas (+ `legacy_id`); FKs filhas resolvidas por um **de-para compartilhado**.
- **`enum → varchar + CHECK`**: `status` (APROVADO/EM_CALIBRACAO/RASCUNHO), `type` (INSTITUCIONAL/REDE), `releaseType` (IPCA/CAED/…).
- **`valueInCents`/`totalInCents`**: já são centavos → mapeamento limpo (avaliar se são derivados e devem ser recomputados).
- **`version float`**: lossy → decidir representação discreta (major.minor).
- **`mpath` (materialized path)**: provável **descarte** (o modelo novo usa state machine, não árvore materializada); preservar a linhagem via `parentId`.

## O ponto crítico — `budget_results.data json`
O `data json` guarda os **inputs dos 4 modelos de cálculo** (IPCA/CAED/despesas pessoais/logísticas). JSON é
proibido no destino → precisa decompor. **Como decompor só se decide junto com a modelagem do cálculo (#317)** —
depende de fazer engenharia reversa do formato real. **Não descartar** (os inputs são necessários para editar/recalcular).

## Dúvidas que travam este módulo (banca/P.O.)
1. **Confirmar:** budget é a **última onda** — migra só depois que `BDG-*` (#315/#316/#317/#318) fecharem e fixarem o schema.
2. **`budget_results.data json`:** como decompor (4 tabelas por modelo, ou 1 tabela esparsa)? — acoplado a #317.
3. **`share_budget_plans`:** confirmar **descarte total** dos links antigos (senha texto + CSV inseguros).
4. **`version` e `mpath`:** representação da versão + descartar path materializado?
