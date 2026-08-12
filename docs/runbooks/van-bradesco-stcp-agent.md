[← Voltar para `docs/`](../README.md)

# 🏦 Runbook — Agente STCP (VAN Bradesco)

| | |
|---|---|
| **Tipo** | Runbook operacional + documento de **handover** |
| **Donos** | Escrito pelo Time de Infra · **a assumir: time de desenvolvimento (`core-api`)** |
| **Público** | Dev responsável pela integração bancária + Infra + Oncall |
| **Última atualização** | 2026-08-10 |
| **Pré-leitura** | `core-api`: **ADR-0060** (transporte via S3, supersedes o relay do 0008) · **ADR-0061** (contrato do bucket) · Inquiry-0002 · BC Integração Bancária |
| **Contrato autoritativo** | O contrato de prefixos e do `status/` é normativo no **ADR-0061**. Este runbook descreve a implementação; em caso de divergência, o ADR vence. |

> **Status:** 🔵 **PLANEJADA**
>
> O que **está validado**: instância provisionada, STCPCLT 5.4.0.0 instalado e licenciado, e
> **conexão real com a VAN do Bradesco** (05/08/2026, 35 arquivos recebidos com sucesso, sessão
> TLS + identificação Odette confirmadas).
>
> O que **NÃO está validado**: **transmissão** (nenhum envio foi exercitado até hoje) e o agente
> descrito neste documento, que foi escrito para destravar a integração mas **nunca rodou em
> produção nem em ciclo completo**.

---

## Índice rápido

- [1. Escopo e handover](#1-escopo-e-handover)
- [2. Onde a transferência S3 ↔ Windows acontece](#2-onde-a-transferência-s3--windows-acontece)
- [3. Contrato com o backend](#3-contrato-com-o-backend)
- [4. Fluxo passo a passo](#4-fluxo-passo-a-passo)
- [5. Decisões de projeto e o porquê](#5-decisões-de-projeto-e-o-porquê)
- [6. Diretórios e arquivos na instância](#6-diretórios-e-arquivos-na-instância)
- [7. Linha de comando do STCPCLT](#7-linha-de-comando-do-stcpclt)
- [8. O script](#8-o-script)
- [9. Agendamento](#9-agendamento)
- [10. Credenciais e acessos](#10-credenciais-e-acessos)
- [11. Como testar sem risco](#11-como-testar-sem-risco)
- [12. Modos de falha conhecidos](#12-modos-de-falha-conhecidos)
- [13. Pendências abertas](#13-pendências-abertas)

---

## 1. Escopo e handover

O agente é **transporte burro**. Ele move arquivo, executa o STCPCLT e registra o que aconteceu.

Ele **não**: interpreta CNAB, conhece segmento, lê código de ocorrência do banco, decide nada de
negócio, nem faz retentativa de remessa. Tudo isso pertence ao backend.

**Handover:** o script foi inicialmente escrito pelo time de Infra como facilitação. A **validação
inicial e a manutenção contínua são do time de desenvolvimento**, que é quem detém o contrato de
dados e o domínio financeiro.

A fronteira, acordada em 2026-08-11, é entre **o software da integração** e **a máquina**:

| Sob o time de desenvolvimento | Sob a Infra |
|---|---|
| o agente (`agente.ps1` e a configuração dele) | a instância EC2, a ENI e os volumes |
| a configuração do cliente STCPCLT: `CTCP.INI`, INI do perfil, certificado, identificação Odette, diretórios | security group, role IAM e políticas por prefixo |
| a tarefa agendada do agente | AWS Backup, janela de patch, alarme de status |
| o contrato de dados com o backend | os buckets e o endpoint da VPC |

Consequência prática: o dev tem **administrador local** na instância. As ACLs que antes protegiam a
configuração do cliente deixaram de ser mecanismo de separação, porque administrador as ignora. A
fronteira passa a ser **acordo**, não controle técnico.

Duas coisas que atravessam a fronteira e exigem aviso mútuo:

- **Colocar o agente em operação** exige a Infra virar `manage_agent_task_during_patch` (§9), senão
  o patch reinicia a máquina sem desligar o agente antes.
- **Mudar caminho, nome de perfil ou estrutura de diretórios do cliente** desatualiza a §6 e a §7
  deste runbook, e pode desalinhar o `user_data` do módulo Terraform.

O script é **versionado** em [`platform/stcp-agent/`](../../platform/stcp-agent/) (§8). A cópia que
roda na instância deve sair do repositório, nunca ser editada direto no disco.

O script é **versionado** em [`platform/stcp-agent/`](../../platform/stcp-agent/) (§8). A cópia que
roda na instância deve sair do repositório, nunca ser editada direto no disco.

---

## 2. Onde a transferência S3 ↔ Windows acontece

**Não existe processo de sincronização separado.** Não há `aws s3 sync` de pasta, DataSync,
Storage Gateway nem volume montado. A transferência é feita **pelo próprio agente, arquivo por
arquivo**, com chamadas explícitas do AWS CLI:

| Sentido | Onde no script | Operação |
|---|---|---|
| S3 → Windows | download da remessa | `aws s3 cp` para a área de espera, com nome temporário |
| Windows → S3 | upload de retorno | `aws s3 cp` da pasta de entrada do perfil |
| Windows → S3 | `Publish-Status` | `aws s3 cp` do JSON de status |
| S3 → S3 | `Move-S3Object` | `aws s3 mv` entre prefixos |

**Por que não sincronização de pasta:** um `sync` rebaixaria objeto já processado e poderia
provocar **retransmissão da mesma remessa**, ou seja, pagamento em duplicidade. A garantia vem de
duas coisas combinadas: o objeto **muda de prefixo** ao ser processado, e o nome é registrado num
controle local antes da transmissão.

---

## 3. Contrato com o backend

> **Normativo no ADR-0061.** O que segue descreve a implementação. Se divergir do ADR, o ADR vence.

Cinco prefixos, dentro do bucket dedicado à VAN bancária. Há bucket separado por ambiente
(homologação e produção); o prefixo de rascunho existe **somente** no de homologação.

| Prefixo | Quem escreve | Significado | Pasta correspondente na instância |
|---|---|---|---|
| `<banco>/saida/` | backend | remessa na fila, ainda não transmitida | pasta de saída do perfil |
| `<banco>/processados/` | agente | remessa transmitida com confirmação | subpasta de backup do perfil |
| `<banco>/falhas/` | agente | sem confirmação, aguarda **revisão humana** | pasta de revisão do agente |
| `<banco>/retorno/` | agente | arquivos recebidos do banco | pasta de entrada do perfil |
| `<banco>/status/` | agente | resultado de cada execução | derivado do log posicional do cliente |
| `<banco>/sandbox/` | backend | rascunho e testes (**só em homologação**) | não é lido por ninguém |

**O estado da remessa é legível pela localização do objeto.** Nada é apagado, nem no S3 nem na
instância.

### Formato do `status/`

Um objeto por remessa, mais um por execução de recepção. O corpo traz um cabeçalho curto com o
veredito do agente e, no campo `logTransferencia`, as **linhas cruas** do log posicional geradas
naquela execução. O parsing posicional é responsabilidade do backend.

O log posicional do cliente tem os campos, por posição:

| Posição | Campo |
|---|---|
| 1 a 14 | data e hora (`AAAAMMDDHHMMSS`) |
| 15 a 18 | código da operação |
| 19 a 48 | perfil |
| 49 a 64 | protocolo |
| 65 a 86 | PID, TID e **resultado** (últimos 6 caracteres; `000000` é sucesso) |
| 87 a 98 | tamanho em bytes |
| adiante | caminho completo, depois descrição e detalhes |

O cabeçalho existe para cobrir o que o log não cobre: execução que não chegou a rodar, timeout, ou
erro do agente antes de acionar o cliente.

**Convenção de chave:**

| Chave | Quando |
|---|---|
| `status/<nome-da-remessa>.json` | resultado normal, um por remessa |
| `status/<nome-da-remessa>.duplicado-<carimbo>.json` | tentativa com nome já processado, **não transmitida** |
| `status/recepcao-<carimbo>.json` | execução de recepção, **apenas** quando houve arquivo recebido ou erro |

O caso de duplicidade usa chave própria de propósito: sobrescrever o status original destruiria a
informação de que a primeira tentativa foi transmitida, fazendo o consumidor concluir o oposto.

**O JSON é gravado em UTF-8 sem BOM.** BOM no início do arquivo faz `JSON.parse` lançar exceção.

### Regra de nome de arquivo (responsabilidade do backend)

O nome deve ser **único e estável por remessa**, idealmente compondo o NSA, e **nunca reutilizado**.
Objeto já gravado em `saida/` não deve ser sobrescrito. Reenvio exige **nova remessa com novo
identificador**. O agente bloqueia nome repetido, mas isso é última linha de defesa, não primeira.

> ⚠️ O nome provavelmente **não é livre**: é por ele que o banco identifica o tipo de arquivo e a
> fila de destino. A nomenclatura da remessa precisa ser confirmada com o Bradesco.

### Retornos sem correspondência

A caixa postal é **do convênio, não do sistema**. Chegam arquivos de retorno referentes a operações
feitas fora da integração, sem correspondência com remessa alguma enviada pelo `core-api`. O backend
precisa tratar isso como caso esperado: processa o que casa, **segrega e alerta** o que não casa, e
nunca falha o lote inteiro por referência desconhecida.

> ⚠️ **Isto vale em produção, não só em teste.** A recepção executa a cada ciclo e **consome a caixa
> inteira**, confirmando recebimento (EERP) de tudo que encontrar. O banco não reenvia. Portanto
> qualquer arquivo destinado a outro sistema ou pessoa que use o mesmo convênio passa a existir
> **apenas no nosso bucket**, sob `retorno/`.
>
> Decisão em aberto, a levar ao alinhamento: **alguém mais consome essa caixa hoje?** Se o
> financeiro depende desses retornos para conciliação, é preciso definir como eles chegam a quem
> usa. Ver §13.

---

## 4. Fluxo passo a passo

1. Lista o prefixo de saída e processa **um arquivo por vez**.
2. Se o nome já consta no controle de processados, **não transmite**: move o objeto para `falhas/` e
   publica status de revisão.
3. Baixa para a área de espera com extensão temporária e só então renomeia, para o cliente nunca
   enxergar arquivo pela metade.
4. Move o arquivo para a pasta de saída do perfil (mesmo volume, portanto atômico).
5. **Registra o nome no controle de processados antes de transmitir.**
6. Executa o STCPCLT em modo **somente transmissão**, passando o nome do arquivo no filtro.
7. Decide o desfecho por **evidência física**: o arquivo saiu da pasta de saída e apareceu na
   subpasta de backup, então transmitiu. Sucesso move o objeto para `processados/`; qualquer outro
   caso move para `falhas/` e o arquivo local vai para revisão.
8. Publica em `status/` o recorte do log daquela execução.
9. Ao final do ciclo, executa o STCPCLT em modo **somente recepção** e sobe para `retorno/` tudo que
   chegou, arquivando o original localmente.

---

## 5. Decisões de projeto e o porquê

**No máximo uma vez, nunca pelo menos uma vez.** O nome entra no controle de processados **antes** da
transmissão. Se o processo morrer no meio, o arquivo **não** é retomado automaticamente: fica em
revisão. Em pagamento, transmitir duas vezes é pior que não transmitir.

**Nunca retransmite sozinho.** Não existe retentativa automática de remessa. Falha exige decisão
humana.

**Um arquivo por execução do cliente.** Com modo somente transmissão e filtro no nome exato, o
resultado é inequivocamente daquele arquivo. Vários arquivos numa execução tornariam impossível saber
qual falhou. O filtro também impede que algo perdido na pasta de saída seja transmitido por acidente.

**Confirmação por evidência física, não por código de retorno.** O perfil está com backup de
transmitidos habilitado, então o arquivo migra de pasta quando o envio dá certo. Isso é mais
confiável que interpretar código de saída, cuja tabela varia entre versões do cliente.

**Entrega atômica.** Download para nome temporário e renomeação ao final, no mesmo volume.

**Lock exclusivo de execução.** Duas execuções nunca se sobrepõem, o que respeita o limite de uma
sessão simultânea do perfil.

**Recorte de log por deslocamento, não por filtro de nome.** O agente lê o tamanho do log antes de
executar e depois só os bytes novos. Assim captura tudo que aquela execução gerou, inclusive linhas
de sessão e de erro que um filtro por nome perderia. A leitura usa compartilhamento de escrita
(o cliente pode ter o arquivo aberto) e decodificação Latin-1/1252, que preserva um byte por
caractere e sustenta o parsing posicional.

**Nada é apagado.** Nem objeto no S3, nem arquivo na instância. Versionamento ligado no bucket
completa a trilha de auditoria.

---

## 6. Diretórios e arquivos na instância

Estrutura criada **pelo próprio STCPCLT**, por perfil, dentro do diretório de dados configurado.
As pastas de trabalho do agente ficam fora dessa árvore.

| Item | Papel |
|---|---|
| `<dir-agente>\agente.ps1` | o script |
| `<dir-agente>\.processados.txt` | controle de nomes já processados |
| `<dir-agente>\.agente.lock` | lock de execução |
| `<dir-logs-agente>\` | log do agente, um arquivo por dia |
| `<dir-espera>\` | área de download antes da entrega ao cliente |
| `<dir-revisao>\` | remessa sem confirmação, aguardando decisão humana |
| `<dir-retornos>\` | retorno já publicado no S3 |
| `<dir-stcp>\Program\stcpclt.exe` | executável do cliente |
| `<dir-stcp>\CTCP.INI` | configuração global |
| `<dir-stcp>\<PERFIL>.INI` | configuração do perfil (contém **senha Odette**) |
| `<dir-stcp>\Certs\` | certificado do servidor do banco |
| `<dir-stcp>\Log\AAAAMMDD.log.txt` | log posicional de transferências |
| `<dir-stcp>\Temp\clcp.err.txt` | código de erro da última execução (auxiliar) |
| `<dir-dados>\<PERFIL>\SAIDA` | fila de transmissão do cliente |
| `<dir-dados>\<PERFIL>\SAIDA\BACKUP` | transmitidos com sucesso |
| `<dir-dados>\<PERFIL>\ENTRADA` | recebidos do banco |
| `<dir-dados>\<PERFIL>\LOG` | log de mensagens do perfil |

> ⚠️ **Nunca faça dump do INI do perfil em canal logado** (SSM Run Command, chamado, e-mail):
> ele contém a senha Odette.

---

## 7. Linha de comando do STCPCLT

O arquivo de configuração é **argumento posicional**, não uma flag.

```
<dir-stcp>\Program\stcpclt.exe "<dir-stcp>\CTCP.INI" -p <PERFIL> -r <tentativas> -t <intervalo> -m <modo> -w 0 [-f <regex>]
```

| Parâmetro | Uso |
|---|---|
| `-p` | nome do perfil |
| `-r` | número de tentativas de conexão |
| `-t` | intervalo em segundos entre tentativas |
| `-m` | modo: `S` somente transmissão, `R` somente recepção, `B` ambos |
| `-f` | filtro por expressão regular |
| `-w 0` | fecha a caixa de diálogo ao final |

> ⚠️ O `-w 0` é **essencial para execução automatizada**: sem ele o processo pode não retornar e a
> tarefa agendada trava. **Ainda não validado na prática.**

O agente usa `-m S` na transmissão e `-m R` na recepção, deliberadamente separados. `-m B` impediria
atribuir o resultado a um arquivo específico.

---

## 8. O script

O código **não vive neste documento nem apenas no disco da instância**. Ele é versionado em
[`platform/stcp-agent/`](../../platform/stcp-agent/):

| Arquivo | Papel |
|---|---|
| [`agente.ps1`](../../platform/stcp-agent/agente.ps1) | o agente, sem valores de ambiente |
| [`agente.config.example.ps1`](../../platform/stcp-agent/agente.config.example.ps1) | modelo de configuração, com placeholders |
| `agente.config.ps1` | configuração real da instância, **não versionada** (no `.gitignore`) |
| [`README.md`](../../platform/stcp-agent/README.md) | instalação e visão geral |

O script carrega a configuração de `agente.config.ps1`, no mesmo diretório, e **aborta se ela não
existir ou se alguma variável obrigatória estiver vazia**. Bucket, prefixos, caminhos e nome de
perfil ficam somente ali, e nenhuma credencial AWS existe em arquivo: o agente usa a role da
instância.

Ao alterar o agente, altere no repositório e leve para a instância a partir dele. Editar direto no
disco da máquina reintroduz o ponto único de falha que essa separação resolve.

---

## 9. Agendamento

Tarefa agendada do Windows, rodando sob a **conta de serviço** (não sob conta de pessoa), com
"executar estando o usuário conectado ou não".

- Intervalo sugerido: **5 minutos**. O lock torna seguro um intervalo menor que o timeout.
- Latência resultante: até um intervalo para começar, mais o tempo da transmissão.
- Ação: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File <dir-agente>\agente.ps1`

Controlar a tarefa (habilitar, desabilitar, executar sob demanda) exige **administrador local**,
porque ela roda sob outra identidade. Ver §10.

### Convivência com o patching do SO

O SO é atualizado pelo **SSM Patch Manager**, provisionado no módulo `module_stcp_ec2`. A política
do Windows permanece com `NoAutoUpdate=1` **de propósito**: sem isso o sistema instalaria e
reiniciaria por conta própria, competindo com a janela.

Duas janelas de manutenção, deliberadamente desacopladas:

| Janela | Horário (America/Sao_Paulo) | O que faz |
|---|---|---|
| patch | domingo 03:00, duração 3h, cutoff 1h | desativa a tarefa do agente, instala patches, reinicia se preciso |
| resume | domingo 07:00 | reativa a tarefa do agente |

A reativação **não** é a última tarefa da janela de patch. Se o patch falhar, estourar o cutoff ou a
instância reiniciar no meio, uma tarefa final não rodaria e o agente ficaria desligado sem ninguém
perceber. Em janela própria ela acontece de qualquer forma, e `Enable-ScheduledTask` é idempotente.
O custo aceito é o agente ficar parado algumas horas na madrugada de domingo, quando o banco não
processa pagamento.

> ⚠️ **Dependência fácil de esquecer.** As tarefas de desligar e religar o agente só existem quando
> `manage_agent_task_during_patch = true` no módulo. Enquanto a tarefa do agente estiver desativada
> de propósito, a flag fica `false`, senão a janela de retomada a habilitaria sozinha e o agente
> entraria em operação (inclusive a recepção, que confirma recebimento ao banco).
>
> **Ao colocar o agente em produção, virar a flag para `true`.** Sem isso o patch reinicia a máquina
> sem desligar o agente antes, e uma remessa em voo termina em revisão humana.

---

## 10. Credenciais e acessos

**Nenhuma credencial AWS configurada na máquina.** O AWS CLI usa a **role da instância**, com
credencial temporária rotacionada pela AWS. Consequência: qualquer processo rodando nessa instância
tem as permissões da role, incluindo escrita nos prefixos de produção.

Permissões da role, restritas por prefixo: leitura em `saida/`; escrita em `processados/`, `falhas/`,
`retorno/` e `status/`; remoção **somente** em `saida/` (necessária porque mover objeto é copiar mais
apagar a origem). A instância **não** tem permissão no bucket de homologação, o que é o que mantém os
ambientes separados.

Acesso humano:

- Administração pela Infra: **SSM Session Manager**. Não há porta de entrada para a aplicação; o
  RDP é restrito ao bastion e serve como break-glass.
- **Dev responsável: conta local nominal com administrador local**, membro de `Remote Desktop Users`,
  alcançada por túnel SSH pelo bastion. Concedido em 2026-08-11, quando a configuração do cliente
  STCPCLT passou para o time de desenvolvimento (§1). É o privilégio que permite controlar a tarefa
  agendada, que roda sob a conta de serviço.
- **Conta de serviço** (`svc_van`): identidade sob a qual a tarefa agendada roda. Não é conta de
  login remoto, não está em `Administrators` nem em `Remote Desktop Users`.
- A senha do `Administrator` local segue como break-glass da Infra, recuperável pelo key pair da
  instância. **Não é compartilhada**: o que dá rastreabilidade é a conta nominal de cada pessoa.

> ⚠️ Como o dev tem administrador, as ACLs de arquivo **não** separam mais responsabilidades nesta
> máquina. A separação descrita na §1 é acordo entre os times, não controle técnico. Mudança do lado
> da infraestrutura (patch, backup, IAM, security group) continua passando pela Infra por combinação,
> não por impedimento.

---

## 11. Como testar sem risco

1. Aponte a configuração para o **bucket de homologação**.
2. **Comente as duas chamadas** de execução do cliente (transmissão e recepção).
3. Coloque um arquivo qualquer no prefixo de saída e rode o script.

Isso exercita download, entrega atômica, controle de processados, lock, publicação em `status/` e
mudança de prefixo, sem tocar no banco.

> ⚠️ **A recepção confirma recebimento ao banco (EERP) e o banco não reenvia.** Como a caixa postal é
> do convênio, ela pode conter arquivos que outras pessoas precisam. Não execute recepção em teste
> sem alinhamento prévio.

Para transmissão real, aguardar a definição da caixa de homologação do banco (§13).

---

## 12. Possíveis modos de falha

| Sintoma | Causa provável | Resolução |
|---|---|---|
| Script sai sem fazer nada | lock de execução anterior preso | conferir se há processo do cliente vivo e remover o lock |
| Objeto vai para `falhas/` mesmo com código de saída 0 | arquivo não apareceu na pasta de backup | conferir se o backup de transmitidos segue habilitado no perfil |
| Timeout na execução do cliente | processo travado, possivelmente falta do `-w 0` | conferir parâmetros e o log posicional |
| `AccessDenied` ao publicar | nome de prefixo no script diferente do autorizado na policy IAM | alinhar prefixo e policy |
| Nome já no controle de processados | backend regravou o mesmo nome | investigar. O bloqueio é proteção contra duplicidade, não defeito |
| Erro de sessão simultânea | duas execuções concorrentes | conferir o lock e o intervalo da tarefa |
| Log posicional desalinhado no backend | leitura com encoding errado | o recorte é publicado em Latin-1/1252, um byte por caractere |

---

## 13. Pendências abertas

| Item | Responsável | Bloqueia |
|---|---|---|
| Nomenclatura do arquivo de remessa, a confirmar com o Bradesco | Dev + Infra | transmissão real |
| Caixa ou serviço de **homologação** do banco, para testar envio sem risco | Dev + Infra | validação ponta a ponta |
| Validação da transmissão (nunca exercitada) | Dev | entrada em produção |
| Confirmar comportamento do `-w 0` em execução automatizada | Dev | agendamento confiável |
| ~~Desligar a atualização automática do cliente~~ | — | **resolvido**: `[Updater] Enabled=0` no `CTCP.INI`, sem tarefa agendada nem serviço de atualização na instância (verificado 2026-08-10) |
| Sincronizar a cópia da instância com a versão do repositório | Dev | handover |
| Definir se **alguém mais consome a caixa do convênio** e como esses retornos chegam a quem usa (§3) | Infra + Financeiro | decisão de operação, não de código |
| `Move-S3Object` não verifica `$LASTEXITCODE`: falha no `mv` faz remessa transmitida aparecer como duplicada em `falhas/` (achado da revisão do PR #30) | Dev | diagnóstico enganoso em produção |
| `Start-Process -PassThru` sem acessar `.Handle`: o `ExitCode` pode vir nulo no PS 5.1 (achado da revisão do PR #30) | Dev | não observado neste ambiente; correção preventiva |
| Rotação do ledger (`.processados.txt`), hoje sem poda e com busca linear | Dev | irrelevante no volume atual |
| ~~ADR novo substituindo a parte de relay do ADR-0008~~ | — | **resolvido**: ADR-0060 faz o `supersedes` parcial do 0008 e ADR-0061 registra o contrato do bucket (verificado 2026-08-11) |

---

## Referências

- `core-api`: [handbook/architecture/adr/0060-van-transport-via-s3-bucket-supersedes-0008-relay.md](https://github.com/ERP-Bem-Comum/core-api/blob/dev/handbook/architecture/adr/0060-van-transport-via-s3-bucket-supersedes-0008-relay.md) (**decisão vigente**: transporte via S3, supersedes parcial do 0008)
- `core-api`: [handbook/architecture/adr/0061-van-bucket-contract-supersedes-0060-pendencies.md](https://github.com/ERP-Bem-Comum/core-api/blob/dev/handbook/architecture/adr/0061-van-bucket-contract-supersedes-0060-pendencies.md) (**contrato normativo** do bucket: prefixos, `status/`, ciclo de vida, caixa do convênio)
- `core-api`: [handbook/architecture/adr/0008-bradesco-integration-architecture.md](https://github.com/ERP-Bem-Comum/core-api/blob/dev/handbook/architecture/adr/0008-bradesco-integration-architecture.md) (arquitetura original, com relay por SSH; **superseded** na parte de relay pelo 0060)
- `core-api`: [handbook/inquiries/0002-bradesco-van-architecture.md](https://github.com/ERP-Bem-Comum/core-api/blob/dev/handbook/inquiries/0002-bradesco-van-architecture.md) (investigação do legado)
- `core-api`: [handbook/domain_questions/financeiro/bounded-contexts/integracao-bancaria.md](https://github.com/ERP-Bem-Comum/core-api/blob/dev/handbook/domain_questions/financeiro/bounded-contexts/integracao-bancaria.md) (modelo de domínio, invariantes de remessa e retorno)
- Manual do fabricante: STCP OFTP Client, Riversoft (tabelas de código de erro por interface)
   - Manual foi compartilhado via email com [lekadecastro](https://github.com/lekadecastro) e [GabrielAderaldo](https://github.com/GabrielAderaldo).
- [Manutenção #95118](https://sgm.codebit.com.br/manutencao/95118) (anotações gerais)