# =============================================================================
# Configuracao do agente STCP (VAN Bradesco) — MODELO
#
# Copie para agente.config.ps1 (ao lado deste arquivo) e preencha com os valores
# reais. O arquivo agente.config.ps1 e IGNORADO pelo git de proposito: caminhos,
# nome de bucket e nome de perfil sao especificos do ambiente.
#
# Nenhuma credencial AWS aqui. O agente usa a role da instancia.
# =============================================================================

# ---------------------------------------------------------------- S3
$Bucket     = '<bucket-van-bancaria-do-ambiente>'
$PfxSaida   = '<banco>/saida/'
$PfxProc    = '<banco>/processados/'
$PfxFalha   = '<banco>/falhas/'        # DEVE bater com a policy IAM da instancia
$PfxRetorno = '<banco>/retorno/'
$PfxStatus  = '<banco>/status/'
$AwsRegion  = '<regiao>'

# ------------------------------------------- Pastas de trabalho do agente
# Criadas pelo script se nao existirem.
$DirEspera   = '<dir-area-de-espera>'
$DirRetornos = '<dir-retornos-ja-enviados>'
$DirRevisao  = '<dir-revisao-humana>'
$DirLog      = '<dir-logs-do-agente>'

# --------------------------------------------- Pastas do cliente STCP
# Criadas pelo PROPRIO cliente, por perfil. O script NAO cria: se faltarem,
# aborta, porque significa configuracao quebrada.
$DirSaida   = '<dir-dados>\<PERFIL>\SAIDA'
$DirBackup  = '<dir-dados>\<PERFIL>\SAIDA\BACKUP'
$DirEntrada = '<dir-dados>\<PERFIL>\ENTRADA'
$DirStcpLog = '<dir-stcp>\Log'

# ------------------------------------------------------- Cliente STCP
$StcpExe      = '<dir-stcp>\Program\stcpclt.exe'
$StcpIni      = '<dir-stcp>\CTCP.INI'
$StcpPerfil   = '<PERFIL>'
$ErrFile      = '<dir-stcp>\Temp\clcp.err.txt'
$StcpRetries  = '<tentativas-de-conexao>'
$StcpInterval = '<intervalo-entre-tentativas-em-segundos>'
$TimeoutSeg   = '<timeout-da-execucao-em-segundos>'

# ------------------------------------------------------------ Agente
$Aws      = '<caminho-completo-do-aws-cli>'
$Ledger   = '<dir-agente>\.processados.txt'
$LockFile = '<dir-agente>\.agente.lock'
