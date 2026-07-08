# De-para — módulo `programs`

> Status: ✅ **IMPLEMENTADO** (ticket `PRG-ETL-BOOTSTRAP`, closed-green).
> Esteira: `scripts/etl/mappers/program.mapper.ts`. Rastreio por registro: `prg_programs.legacy_id`.

## `programs` (legado) → `prg_programs` (novo)

| Coluna legada | Tipo legado | Campo destino | Transformação |
|---|---|---|---|
| `id` | int PK | *(gera UUID)* + **`legacy_id`** | Gera código UUID novo; o número antigo vai para a etiqueta `legacy_id`. |
| `id` | int | `program_number` | Reusa o número antigo como número de exibição (determinístico, único). |
| `name` | varchar | `name` | Validado pelo domínio (mín. 2 caracteres). Falha → **quarentena** (`program-name-required`). |
| `abbreviation` | varchar (UNIQUE) | `sigla` | Validado pelo domínio (formato da sigla). Falha → **quarentena**. |
| `director` | varchar | `director` | `trim`; vazio → `null`. |
| `description` | longtext | `general_characteristics` | `trim`; vazio → `null`. |
| `logo` | varchar | ❌ **descartado** (`logo_key = null`) | O `logo` legado é uma URL/caminho, não uma chave de storage S3 válida. Nulificado para não corromper o contrato do campo. **Re-upload do logo é uma fatia futura.** |
| `active` | tinyint | `status` (+ `deactivated_at`) | `1` → nasce ATIVO. `0` → cria ATIVO e aplica a transição de domínio `deactivate` (estado Inativo pelas regras, não por injeção). |
| `createdAt` | datetime | `created_at` (e `now` do agregado) | Usado como data de criação; se inválida, relógio do sistema. |
| `updatedAt` | datetime | `updated_at` / `deactivated_at` | Base do `deactivated_at` quando `active=0`. |

## O que se preserva vs o que se perde
- **Preserva:** identidade (via `legacy_id` + `program_number`), nome, sigla, diretor, características, e o estado ativo/inativo (pelas regras de domínio).
- **Perde (consciente):** `logo` (URL incompatível com o storage novo) — registrado como pendência de re-upload.

## Quarentena (o que é rejeitado)
- Nome com menos de 2 caracteres → `program-name-required`.
- Sigla fora do formato → erro do domínio de Sigla.
- (Erros são acumulados: um registro com nome curto **e** sigla inválida reporta os dois de uma vez.)

## Como consultar depois
```sql
-- de onde veio este programa?  → olhe o legacy_id
SELECT id, program_number, name, legacy_id FROM prg_programs WHERE legacy_id = 5;
-- quantos programas foram migrados (têm etiqueta)?
SELECT COUNT(*) FROM prg_programs WHERE legacy_id IS NOT NULL;
```
