#Requires -Version 5.1
<#
.SYNOPSIS
  Agente de transporte da integracao VAN Bradesco (STCPCLT).

.DESCRIPTION
  Move arquivo de remessa do S3 para a pasta de saida do perfil STCP, executa o
  cliente, publica o resultado no S3 e recolhe os retornos do banco.

  Transporte burro: NAO interpreta CNAB, NAO le codigo de ocorrencia do banco e
  NAO decide nada de negocio. Nao retransmite remessa automaticamente.

  Documentacao, decisoes de projeto e modos de falha:
  docs/runbooks/van-bradesco-stcp-agent.md

.NOTES
  Configuracao: agente.config.ps1 (nao versionado) ao lado deste arquivo.
  Parta de agente.config.example.ps1.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ===================== Configuracao (externa, nao versionada) =====================
$cfgPath = Join-Path $PSScriptRoot 'agente.config.ps1'
if (-not (Test-Path $cfgPath)) {
  Write-Error "Configuracao nao encontrada: $cfgPath. Copie agente.config.example.ps1 e preencha."
  exit 1
}
. $cfgPath

$obrigatorias = @(
  'Bucket','PfxSaida','PfxProc','PfxFalha','PfxRetorno','PfxStatus',
  'DirEspera','DirSaida','DirBackup','DirEntrada','DirStcpLog',
  'DirRetornos','DirRevisao','DirLog',
  'StcpExe','StcpIni','StcpPerfil','ErrFile',
  'StcpRetries','StcpInterval','TimeoutSeg',
  'Aws','AwsRegion','Ledger','LockFile'
)
foreach ($v in $obrigatorias) {
  $val = Get-Variable -Name $v -ValueOnly -ErrorAction SilentlyContinue
  if ([string]::IsNullOrWhiteSpace([string]$val)) {
    Write-Error "Variavel de configuracao obrigatoria nao definida ou vazia: `$$v"
    exit 1
  }
}
# =================================================================================

$env:AWS_DEFAULT_REGION = $AwsRegion

# Pastas de trabalho do agente: cria se faltar.
foreach ($d in @($DirEspera,$DirRetornos,$DirRevisao,$DirLog)) {
  if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d | Out-Null }
}

$logFile = Join-Path $DirLog ("agente-" + (Get-Date -Format 'yyyyMMdd') + ".log")
function Write-Log($msg) {
  $line = "[{0}] {1}" -f (Get-Date).ToUniversalTime().ToString('s'), $msg
  Add-Content -Path $logFile -Value $line -Encoding utf8
}

# Pastas e binarios do STCP: NAO cria. Se faltar, e configuracao quebrada.
foreach ($p in @($StcpExe,$StcpIni,$DirSaida,$DirEntrada,$DirStcpLog,$Aws)) {
  if (-not (Test-Path $p)) {
    Write-Log "ABORTADO: caminho obrigatorio nao encontrado: $p"
    exit 1
  }
}

try {
  $lock = [System.IO.File]::Open($LockFile,'OpenOrCreate','ReadWrite','None')
} catch {
  Write-Log 'Execucao anterior ainda em andamento. Encerrando.'
  exit 0
}

# ---------------------- Recorte do log de transferencias ----------------------
function Get-CaminhoLogDia {
  Join-Path $DirStcpLog ((Get-Date -Format 'yyyyMMdd') + '.log.txt')
}

function Get-LogState {
  $path = Get-CaminhoLogDia
  $len  = 0
  if (Test-Path $path) { $len = (Get-Item $path).Length }
  return @{ Path = $path; Offset = $len }
}

function Read-LogDelta($state) {
  $linhas = @()
  $paths  = @($state.Path)
  $atual  = Get-CaminhoLogDia
  if ($atual -ne $state.Path) { $paths += $atual }   # virada de dia durante a execucao

  foreach ($p in $paths) {
    if (-not (Test-Path $p)) { continue }
    $inicio = if ($p -eq $state.Path) { $state.Offset } else { 0 }
    # FileShare ReadWrite: o cliente pode estar com o arquivo aberto.
    $fs = [System.IO.File]::Open($p,'Open','Read','ReadWrite')
    try {
      if ($fs.Length -gt $inicio) {
        $fs.Seek($inicio,'Begin') | Out-Null
        $tam = $fs.Length - $inicio
        $buf = New-Object byte[] $tam
        [void]$fs.Read($buf, 0, $tam)
        # Latin-1/1252: preserva 1 byte = 1 caractere, essencial para leitura posicional.
        $txt = [System.Text.Encoding]::GetEncoding(1252).GetString($buf)
        $linhas += ($txt -split "`r?`n" | Where-Object { $_.Trim() -ne '' })
      }
    } finally { $fs.Close() }
  }
  return ,$linhas
}

function New-ResultadoVazio {
  @{ ExitCode = $null; ErrCode = $null; LogLinhas = @() }
}

function Get-ErrCode {
  if (Test-Path $ErrFile) {
    $c = (Get-Content $ErrFile -Raw -ErrorAction SilentlyContinue)
    if ($c) { return $c.Trim() }
  }
  return $null
}

function Invoke-Stcp($modo, $filtro) {
  if (Test-Path $ErrFile) { Remove-Item $ErrFile -Force -ErrorAction SilentlyContinue }

  # Marca a posicao do log ANTES de executar.
  $state = Get-LogState

  $argumentos = @("`"$StcpIni`"", '-p', $StcpPerfil,
                  '-r', $StcpRetries, '-t', $StcpInterval,
                  '-m', $modo, '-w', '0')
  if ($filtro) { $argumentos += @('-f', $filtro) }

  Write-Log ("Executando: {0} {1}" -f $StcpExe, ($argumentos -join ' '))
  $proc = Start-Process -FilePath $StcpExe -ArgumentList $argumentos -PassThru -WindowStyle Hidden

  if (-not $proc.WaitForExit([int]$TimeoutSeg * 1000)) {
    Write-Log "TIMEOUT de $TimeoutSeg s. Encerrando o processo."
    try { $proc.Kill() } catch {}
    Start-Sleep -Seconds 2
    return @{ ExitCode = -999; ErrCode = 'timeout'; LogLinhas = (Read-LogDelta $state) }
  }

  return @{
    ExitCode  = $proc.ExitCode
    ErrCode   = (Get-ErrCode)
    LogLinhas = (Read-LogDelta $state)
  }
}

function Publish-Status($arquivo, $res, $situacao, $detalhe) {
  $obj = [ordered]@{
    arquivo          = $arquivo
    executadoEm      = (Get-Date).ToUniversalTime().ToString('o')
    situacao         = $situacao        # transmitido | falha | revisao | recepcao
    detalhe          = $detalhe
    exitCode         = $res.ExitCode
    codigoStcp       = $res.ErrCode     # diagnostico auxiliar, fora do contrato
    logTransferencia = @($res.LogLinhas)
  }
  $tmp = Join-Path $env:TEMP ("status-" + [guid]::NewGuid().ToString() + ".json")
  # UTF-8 SEM BOM. O 'Set-Content -Encoding utf8' do PS 5.1 grava BOM, e BOM no
  # inicio do arquivo faz JSON.parse() do consumidor lancar excecao.
  $corpo = $obj | ConvertTo-Json -Depth 4
  [System.IO.File]::WriteAllText($tmp, $corpo, (New-Object System.Text.UTF8Encoding($false)))
  & $Aws s3 cp $tmp "s3://$Bucket/$PfxStatus$arquivo.json" --only-show-errors
  if ($LASTEXITCODE -ne 0) { Write-Log "FALHA ao publicar status de $arquivo" }
  Remove-Item $tmp -Force -ErrorAction SilentlyContinue
}

function Move-S3Object($key, $destPrefix) {
  $nome = Split-Path $key -Leaf
  & $Aws s3 mv "s3://$Bucket/$key" "s3://$Bucket/$destPrefix$nome" --only-show-errors
}

try {
  # ======================= 1. Remessas pendentes no S3 =======================
  $raw = & $Aws s3api list-objects-v2 --bucket $Bucket --prefix $PfxSaida --output json
  $pendentes = @()
  if ($raw) {
    $json = $raw | ConvertFrom-Json
    if ($json.PSObject.Properties['Contents']) {
      $pendentes = @($json.Contents | Where-Object { $_.Key -ne $PfxSaida } | Sort-Object Key)
    }
  }
  if ($pendentes.Count -eq 0) { Write-Log 'Nenhuma remessa pendente.' }

  $jaProcessados = @()
  if (Test-Path $Ledger) { $jaProcessados = @(Get-Content $Ledger) }

  foreach ($obj in $pendentes) {
    $key  = $obj.Key
    $nome = Split-Path $key -Leaf

    # Anomalia: nome repetido. Nao retransmite, manda para revisao.
    # O status vai sob chave PROPRIA, com carimbo, para NAO sobrescrever o status
    # da primeira tentativa: ela pode ter sido 'transmitido', e sobrescrever faria
    # o consumidor acreditar que uma remessa enviada nao foi enviada.
    if ($jaProcessados -contains $nome) {
      Write-Log "IGNORADO (ja consta no ledger): $nome"
      Move-S3Object $key $PfxFalha
      $carimboDup = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
      Publish-Status "$nome.duplicado-$carimboDup" (New-ResultadoVazio) 'revisao' `
        "Nome ja processado anteriormente. NAO retransmitido. Remessa de origem: $nome"
      continue
    }

    Write-Log "Processando remessa: $nome"

    # Download atomico: nome temporario, renomeia so ao concluir.
    $parcial = Join-Path $DirEspera ($nome + '.part')
    $pronto  = Join-Path $DirEspera $nome
    & $Aws s3 cp "s3://$Bucket/$key" $parcial --only-show-errors
    if ($LASTEXITCODE -ne 0) { Write-Log "Falha no download, nova tentativa no proximo ciclo: $nome"; continue }
    Move-Item -Path $parcial -Destination $pronto -Force

    # Entrega atomica na pasta de saida do perfil (mesmo volume).
    $alvo = Join-Path $DirSaida $nome
    Move-Item -Path $pronto -Destination $alvo -Force

    # Registra a INTENCAO antes de transmitir: no maximo uma vez.
    Add-Content -Path $Ledger -Value $nome -Encoding utf8

    $res = Invoke-Stcp 'S' ([regex]::Escape($nome))
    Write-Log ("Resultado: exit={0} clcp.err={1} linhasLog={2} para {3}" -f `
               $res.ExitCode, $res.ErrCode, @($res.LogLinhas).Count, $nome)

    # Desfecho por evidencia fisica: saiu de SAIDA e apareceu em BACKUP.
    $aindaNaSaida = Test-Path $alvo
    $noBackup     = Test-Path (Join-Path $DirBackup $nome)

    if ($noBackup -or (-not $aindaNaSaida -and $res.ExitCode -eq 0)) {
      Move-S3Object $key $PfxProc
      Publish-Status $nome $res 'transmitido' 'Arquivo saiu de SAIDA e consta em BACKUP.'
      Write-Log "TRANSMITIDO: $nome"
    }
    else {
      if ($aindaNaSaida) { Move-Item $alvo (Join-Path $DirRevisao $nome) -Force }
      Move-S3Object $key $PfxFalha
      Publish-Status $nome $res 'falha' `
        'Sem confirmacao de transmissao. NAO sera retransmitido automaticamente.'
      Write-Log "FALHA (requer revisao humana): $nome"
    }
  }

  # ============================= 2. Recepcao =============================
  # ATENCAO: a recepcao confirma recebimento ao banco (EERP) e o banco nao
  # reenvia. A caixa postal e do convenio, nao do sistema.
  $resRx = Invoke-Stcp 'R' $null
  Write-Log ("Recepcao: exit={0} clcp.err={1} linhasLog={2}" -f `
             $resRx.ExitCode, $resRx.ErrCode, @($resRx.LogLinhas).Count)

  $recebidos = @(Get-ChildItem -Path $DirEntrada -File)
  foreach ($f in $recebidos) {
    $n = $f.Name
    & $Aws s3 cp $f.FullName "s3://$Bucket/$PfxRetorno$n" --only-show-errors
    if ($LASTEXITCODE -eq 0) {
      Move-Item $f.FullName (Join-Path $DirRetornos $n) -Force
      Write-Log "Retorno enviado ao S3: $n"
    } else {
      Write-Log "Falha ao subir retorno, mantido localmente: $n"
    }
  }

  # Publica status de recepcao SOMENTE quando ha o que dizer. Recepcao sem arquivo
  # e sem erro e o caso normal, e caso normal nao precisa de objeto no S3: com
  # execucao a cada 5 min, isso geraria ~288 objetos por dia sem informacao. Toda
  # execucao segue registrada no log local do agente.
  if ($recebidos.Count -gt 0 -or ($null -ne $resRx.ExitCode -and $resRx.ExitCode -ne 0)) {
    $carimbo = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    Publish-Status "recepcao-$carimbo" $resRx 'recepcao' `
      ("Arquivos recebidos nesta execucao: " + $recebidos.Count)
  }
}
finally {
  $lock.Close()
}
