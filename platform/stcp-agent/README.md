[← Voltar para `platform/`](../README.md)

# 🏦 `stcp-agent/` — Agente de transporte da VAN Bradesco

| | |
|---|---|
| **Tipo** | Artefato operacional (script PowerShell executado na instância Windows do STCPCLT) |
| **Decisão-mãe** | `core-api`: **ADR-0060** (transporte via S3, supersedes o relay do ADR-0008) e **ADR-0061** (contrato normativo do bucket) |
| **Runbook** | [`van-bradesco-stcp-agent.md`](../../docs/runbooks/van-bradesco-stcp-agent.md) — contrato de prefixos, fluxo, decisões, modos de falha, acessos |
| **Donos** | Escrito pela Infra · **a assumir: time de desenvolvimento (`core-api`)** |
| **Status** | 🔵 **PLANEJADA** — a conexão com a VAN está validada; **o agente nunca rodou em ciclo completo** e a transmissão nunca foi exercitada |

> ### ⚠️ Sobre os valores de configuração
> O script **não contém valores**. Bucket, prefixos, caminhos e nome de perfil vivem em
> `agente.config.ps1`, que é **ignorado pelo git** (mesmo tratamento dado a `*.tfvars`).
> Parta de [`agente.config.example.ps1`](agente.config.example.ps1), que traz apenas placeholders.
>
> **Nenhuma credencial AWS** em arquivo algum: o agente usa a **role da instância**.

---

## Arquivos

| Arquivo | Papel |
|---|---|
| [`agente.ps1`](agente.ps1) | o agente. Versionado, sem valores de ambiente |
| [`agente.config.example.ps1`](agente.config.example.ps1) | modelo de configuração, com placeholders |
| `agente.config.ps1` | configuração real, **não versionada**, criada na instância |

---

## O que o agente faz

Transporte burro entre o S3 e a pasta de trabalho do cliente STCPCLT:

1. Pega uma remessa do prefixo de saída, uma por vez.
2. Baixa com nome temporário e entrega na pasta de saída do perfil, de forma atômica.
3. Registra o nome num controle local **antes** de transmitir.
4. Executa o STCPCLT em modo somente transmissão, filtrando pelo nome do arquivo.
5. Confirma o envio por evidência física (o arquivo migra para a subpasta de backup).
6. Move o objeto no S3 para `processados/` ou `falhas/` e publica o resultado em `status/`.
7. Executa o cliente em modo somente recepção e publica os retornos.

Ele **não** interpreta CNAB, não lê código de ocorrência do banco, não decide nada de negócio e
**nunca retransmite remessa automaticamente**. Falha vai para revisão humana.

O porquê de cada decisão está na §5 do runbook.

---

## Como instalar na instância

1. Copiar `agente.ps1` e `agente.config.example.ps1` para a pasta do agente na instância.
2. Renomear o modelo para `agente.config.ps1` e preencher os valores do ambiente.
3. Conferir que o AWS CLI está instalado e que a role da instância tem as permissões por prefixo.
4. Registrar a tarefa agendada sob a **conta de serviço**, nunca sob conta de pessoa.

Detalhamento, teste sem risco e modos de falha: ver o runbook.

> ⚠️ A etapa de **recepção** confirma recebimento ao banco (EERP) e o banco não reenvia. A caixa
> postal é do convênio, não do sistema. Não execute recepção em teste sem alinhamento prévio.
