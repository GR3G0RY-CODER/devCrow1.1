# ===========================================================================
#  run_devCrow_automation.ps1
#  Orquestrador Local — devCrow1.1
#  Stack: Node.js 20 LTS | PostgreSQL 15+ | Python 3.11+ (venv)
#
#  Uso:
#    .\run_devCrow_automation.ps1
#    .\run_devCrow_automation.ps1 -SessionId "uuid-aqui" -Browser firefox
#    .\run_devCrow_automation.ps1 -SkipDepsCheck -HeadlessMode -TargetsFile ".\interRelacionamento\targets.json"
#
#  Requisitos:
#    - PowerShell 7+ (pwsh) ou Windows PowerShell 5.1
#    - Node.js >= 20 e npm no PATH
#    - Python >= 3.11 no PATH
#    - PostgreSQL 15+ instalado como serviço Windows
# ===========================================================================

[CmdletBinding()]
param(
    [string]  $SessionId        = [System.Guid]::NewGuid().ToString(),
    [string]  $TargetsFile      = ".\interRelacionamento\targets.json",
    [string]  $Browser          = "chrome",
    [switch]  $HeadlessMode,
    [switch]  $SkipDepsCheck,
    [int]     $BackendPort      = 3000,
    [int]     $BackendWaitSec   = 5,
    [string]  $VenvDir          = ".venv",
    [string]  $RequirementsFile = ".\requirements-automation.txt",
    [string]  $LogDir           = ".\logs"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ─── Paleta de Cores para Output ────────────────────────────────────────────
$C = @{
    Reset   = "`e[0m"
    Bold    = "`e[1m"
    Green   = "`e[32m"
    Yellow  = "`e[33m"
    Red     = "`e[31m"
    Cyan    = "`e[36m"
    Magenta = "`e[35m"
}

function Write-Step  { param($Msg) Write-Host "$($C.Cyan)$($C.Bold)[STEP]$($C.Reset) $Msg" }
function Write-Ok    { param($Msg) Write-Host "$($C.Green)[OK]$($C.Reset)   $Msg" }
function Write-Warn  { param($Msg) Write-Host "$($C.Yellow)[WARN]$($C.Reset) $Msg" }
function Write-Fail  { param($Msg) Write-Host "$($C.Red)[FAIL]$($C.Reset) $Msg"; exit 1 }
function Write-Info  { param($Msg) Write-Host "$($C.Magenta)[INFO]$($C.Reset) $Msg" }

# ─── Cabeçalho ──────────────────────────────────────────────────────────────
Clear-Host
Write-Host "$($C.Bold)$($C.Cyan)"
Write-Host "  ██████╗ ███████╗██╗   ██╗ ██████╗██████╗  ██████╗ ██╗    ██╗"
Write-Host "  ██╔══██╗██╔════╝██║   ██║██╔════╝██╔══██╗██╔═══██╗██║    ██║"
Write-Host "  ██║  ██║█████╗  ██║   ██║██║     ██████╔╝██║   ██║██║ █╗ ██║"
Write-Host "  ██║  ██║██╔══╝  ╚██╗ ██╔╝██║     ██╔══██╗██║   ██║██║███╗██║"
Write-Host "  ██████╔╝███████╗ ╚████╔╝ ╚██████╗██║  ██║╚██████╔╝╚███╔███╔╝"
Write-Host "  ╚═════╝ ╚══════╝  ╚═══╝   ╚═════╝╚═╝  ╚═╝ ╚═════╝  ╚══╝╚══╝ "
Write-Host "  devCrow 1.1 — Orquestrador de Automação Híbrida$($C.Reset)"
Write-Host ""
Write-Info "Session-ID  : $SessionId"
Write-Info "Targets     : $TargetsFile"
Write-Info "Browser     : $Browser$(if ($HeadlessMode) { ' (headless)' })"
Write-Info "Backend     : http://localhost:$BackendPort"
Write-Host ""

# ─── Funções Auxiliares ──────────────────────────────────────────────────────

function Assert-CommandExists {
    param([string]$Cmd, [string]$HintMsg)
    if (-not (Get-Command $Cmd -ErrorAction SilentlyContinue)) {
        Write-Fail "'$Cmd' não encontrado no PATH. $HintMsg"
    }
}

function Get-PostgresServiceName {
    $svc = Get-Service -Name "postgresql*" -ErrorAction SilentlyContinue |
           Where-Object { $_.Status -ne "Not Found" } |
           Select-Object -First 1
    return $svc
}

function Wait-BackendReady {
    param([int]$Port, [int]$MaxAttempts = 20)
    $url = "http://localhost:$Port/health"
    Write-Step "Aguardando backend responder em $url ..."
    for ($i = 1; $i -le $MaxAttempts; $i++) {
        try {
            $r = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 3 -ErrorAction Stop
            if ($r.StatusCode -eq 200) {
                Write-Ok "Backend pronto após $i tentativa(s)."
                return $true
            }
        } catch { }
        Start-Sleep -Milliseconds 800
    }
    return $false
}

function New-LogDir {
    if (-not (Test-Path $LogDir)) {
        New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
        Write-Ok "Diretório de logs criado: $LogDir"
    }
}

# ─── PASSO 1: Validação de Pré-requisitos ───────────────────────────────────
Write-Step "PASSO 1/6 — Verificando pré-requisitos do sistema..."

Assert-CommandExists "node"   "Instale Node.js >= 20 em https://nodejs.org"
Assert-CommandExists "npm"    "Instale Node.js >= 20 em https://nodejs.org"
Assert-CommandExists "python" "Instale Python >= 3.11 em https://python.org"

$nodeVersion = (node --version) -replace "v", ""
$nodeMajor   = [int]($nodeVersion.Split(".")[0])
if ($nodeMajor -lt 20) {
    Write-Fail "Node.js $nodeVersion detectado. Versão mínima: 20.x"
}
Write-Ok "Node.js v$nodeVersion detectado."

$pythonVersion = python --version 2>&1
Write-Ok "$pythonVersion detectado."

# ─── PASSO 2: Verificação do Serviço PostgreSQL ─────────────────────────────
Write-Step "PASSO 2/6 — Verificando serviço PostgreSQL..."

$pgService = Get-PostgresServiceName
if ($null -eq $pgService) {
    Write-Fail "Nenhum serviço PostgreSQL encontrado. Instale PostgreSQL 15+ e configure-o como serviço Windows."
}

if ($pgService.Status -ne "Running") {
    Write-Warn "Serviço '$($pgService.Name)' está '$($pgService.Status)'. Tentando iniciar..."
    try {
        Start-Service -Name $pgService.Name
        Start-Sleep -Seconds 3
        $pgService.Refresh()
        if ($pgService.Status -ne "Running") {
            Write-Fail "Não foi possível iniciar '$($pgService.Name)'. Verifique os logs do PostgreSQL."
        }
        Write-Ok "Serviço '$($pgService.Name)' iniciado com sucesso."
    } catch {
        Write-Fail "Erro ao iniciar PostgreSQL: $_"
    }
} else {
    Write-Ok "Serviço '$($pgService.Name)' está RUNNING."
}

# ─── PASSO 3: Dependências Node.js ──────────────────────────────────────────
Write-Step "PASSO 3/6 — Verificando dependências Node.js..."

if ($SkipDepsCheck) {
    Write-Warn "Flag -SkipDepsCheck ativo. Pulando instalação de dependências."
} else {
    $nodeModulesPath = ".\node_modules"
    $packageJson     = ".\package.json"

    if (-not (Test-Path $packageJson)) {
        Write-Fail "package.json não encontrado. Execute o script a partir da raiz do projeto devCrow1.1."
    }

    $needsInstall = $false
    if (-not (Test-Path $nodeModulesPath)) {
        Write-Warn "node_modules ausente. Executando npm install..."
        $needsInstall = $true
    } else {
        # Verifica se package.json foi modificado após node_modules
        $pkgTime  = (Get-Item $packageJson).LastWriteTime
        $nmTime   = (Get-Item $nodeModulesPath).LastWriteTime
        if ($pkgTime -gt $nmTime) {
            Write-Warn "package.json modificado após última instalação. Re-instalando..."
            $needsInstall = $true
        }
    }

    if ($needsInstall) {
        npm install --prefer-offline 2>&1 | Tee-Object -FilePath "$LogDir\npm_install.log"
        if ($LASTEXITCODE -ne 0) {
            Write-Fail "npm install falhou. Verifique $LogDir\npm_install.log"
        }
        Write-Ok "Dependências Node.js instaladas."
    } else {
        Write-Ok "node_modules atualizado. Nenhuma reinstalação necessária."
    }
}

# ─── PASSO 4: Ambiente Virtual Python + Dependências ────────────────────────
Write-Step "PASSO 4/6 — Verificando virtualenv Python e dependências..."

if ($SkipDepsCheck) {
    Write-Warn "Flag -SkipDepsCheck ativo. Pulando verificação do venv."
} else {
    if (-not (Test-Path $VenvDir)) {
        Write-Warn "Virtualenv '$VenvDir' não encontrado. Criando..."
        python -m venv $VenvDir
        if ($LASTEXITCODE -ne 0) { Write-Fail "Falha ao criar virtualenv." }
        Write-Ok "Virtualenv criado em $VenvDir"
    }

    # Determina o caminho do pip do venv
    $pipExe    = Join-Path $VenvDir "Scripts\pip.exe"
    $pythonExe = Join-Path $VenvDir "Scripts\python.exe"

    if (-not (Test-Path $pipExe)) {
        Write-Fail "pip não encontrado no venv em '$pipExe'. O venv pode estar corrompido. Delete '$VenvDir' e tente novamente."
    }

    if (-not (Test-Path $RequirementsFile)) {
        Write-Fail "Arquivo de requirements '$RequirementsFile' não encontrado."
    }

    Write-Info "Instalando/atualizando dependências Python do venv..."
    & $pipExe install --quiet --upgrade pip 2>&1 | Out-Null
    & $pipExe install --quiet -r $RequirementsFile 2>&1 | Tee-Object -FilePath "$LogDir\pip_install.log"
    if ($LASTEXITCODE -ne 0) {
        Write-Fail "pip install falhou. Verifique $LogDir\pip_install.log"
    }
    Write-Ok "Dependências Python instaladas/verificadas."

    # Playwright: instala drivers de browser se necessário
    Write-Info "Verificando drivers Playwright..."
    & $pythonExe -m playwright install chromium --quiet 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Write-Ok "Driver Playwright (chromium) pronto."
    } else {
        Write-Warn "Playwright install retornou código diferente de zero. Automação com Playwright pode falhar."
    }
}

# ─── Preparação de Logs ──────────────────────────────────────────────────────
New-LogDir
$timestamp      = Get-Date -Format "yyyyMMdd_HHmmss"
$backendLogFile = "$LogDir\backend_${timestamp}.log"
$agentLogFile   = "$LogDir\automator_${timestamp}.log"

# ─── PASSO 5: Iniciar Backend Node.js ───────────────────────────────────────
Write-Step "PASSO 5/6 — Iniciando servidor backend Node.js (porta $BackendPort)..."

# Verifica se a porta já está em uso
$portInUse = (Get-NetTCPConnection -LocalPort $BackendPort -State Listen -ErrorAction SilentlyContinue)
if ($portInUse) {
    Write-Warn "Porta $BackendPort já está em uso. Um processo backend pode já estar ativo."
    $backendReady = Wait-BackendReady -Port $BackendPort -MaxAttempts 5
    if (-not $backendReady) {
        Write-Fail "Porta $BackendPort ocupada mas /health não respondeu. Libere a porta e tente novamente."
    }
} else {
    $envVars = @{
        "NODE_ENV"              = "development"
        "PORT"                  = "$BackendPort"
        "LOG_LEVEL"             = "info"
        "GATILHO_77_THRESHOLD"  = "77"
        "MONITOR_INTERVAL_MS"   = "15000"
    }

    # Injeta variáveis no processo filho
    $envVars.GetEnumerator() | ForEach-Object {
        [System.Environment]::SetEnvironmentVariable($_.Key, $_.Value, "Process")
    }

    $backendProc = Start-Process `
        -FilePath "node" `
        -ArgumentList "server.js" `
        -RedirectStandardOutput $backendLogFile `
        -RedirectStandardError  "$LogDir\backend_err_${timestamp}.log" `
        -NoNewWindow `
        -PassThru

    Write-Info "Backend PID: $($backendProc.Id) | Log: $backendLogFile"
    Start-Sleep -Seconds $BackendWaitSec

    $backendReady = Wait-BackendReady -Port $BackendPort
    if (-not $backendReady) {
        Write-Fail "Backend não respondeu em $BackendPort após $BackendWaitSec segundos. Verifique $backendLogFile"
    }
}

# ─── PASSO 6: Iniciar Agente Python (automator.py) ──────────────────────────
Write-Step "PASSO 6/6 — Iniciando agente automator.py..."

if (-not (Test-Path $TargetsFile)) {
    Write-Fail "targets.json não encontrado em '$TargetsFile'. Gere o arquivo antes de executar."
}

$pythonExeFinal = if ($SkipDepsCheck) { "python" } else { Join-Path $VenvDir "Scripts\python.exe" }

$agentArgs = @(
    "automator.py",
    "--targets", $TargetsFile,
    "--session-id", $SessionId,
    "--browser", $Browser
)
if ($HeadlessMode) { $agentArgs += "--headless" }

[System.Environment]::SetEnvironmentVariable("SESSION_ID",        $SessionId,             "Process")
[System.Environment]::SetEnvironmentVariable("BACKEND_BASE_URL",  "http://localhost:$BackendPort", "Process")
[System.Environment]::SetEnvironmentVariable("SOCKET_URL",        "http://localhost:$BackendPort", "Process")
[System.Environment]::SetEnvironmentVariable("BOT_VERSION",       "devCrow/1.1",          "Process")
[System.Environment]::SetEnvironmentVariable("SCREENSHOT_DIR",    ".\artifacts\screenshots", "Process")

$agentProc = Start-Process `
    -FilePath $pythonExeFinal `
    -ArgumentList $agentArgs `
    -RedirectStandardOutput $agentLogFile `
    -RedirectStandardError  "$LogDir\automator_err_${timestamp}.log" `
    -NoNewWindow `
    -PassThru

Write-Info "Agente PID  : $($agentProc.Id) | Log: $agentLogFile"

# ─── Painel de Monitoramento em Tempo Real ───────────────────────────────────
Write-Host ""
Write-Host "$($C.Bold)$($C.Green)━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━$($C.Reset)"
Write-Host "$($C.Bold) devCrow 1.1 — EXECUÇÃO INICIADA$($C.Reset)"
Write-Host "$($C.Bold)━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━$($C.Reset)"
Write-Info "Session-ID   : $SessionId"
Write-Info "Backend URL  : http://localhost:$BackendPort"
Write-Info "Monitor API  : http://localhost:$BackendPort/monitor/status"
Write-Info "Status Sess  : http://localhost:$BackendPort/automacao/sessao/$SessionId/status"
Write-Info "Backend Log  : $backendLogFile"
Write-Info "Agente Log   : $agentLogFile"
Write-Host "$($C.Bold)━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━$($C.Reset)"
Write-Host ""
Write-Info "Pressione CTRL+C no agente para pausar. Monitore em tempo real em: http://localhost:$BackendPort/monitor/status"
Write-Host ""
Write-Host "$($C.Yellow)Pressione Ctrl+C para encerrar todos os processos.$($C.Reset)"
Write-Host ""

# ─── Loop de Watchdog ────────────────────────────────────────────────────────
# Mantém o script ativo e monitora se os processos ainda estão em execução
try {
    while ($true) {
        Start-Sleep -Seconds 10

        $agentStillRunning = -not $agentProc.HasExited

        if (-not $agentStillRunning) {
            Write-Warn "Agente Python encerrou (Exit: $($agentProc.ExitCode))."
            Write-Info "Relatório salvo em $agentLogFile"

            # Verifica se foi encerrado com erro ou normalmente
            if ($agentProc.ExitCode -ne 0) {
                Write-Warn "Exit code diferente de zero. Verifique $LogDir\automator_err_${timestamp}.log"
            } else {
                Write-Ok "Agente encerrou com sucesso (Exit: 0)."
            }
            break
        }
    }
} finally {
    Write-Step "Encerrando processos..."

    if (-not $agentProc.HasExited) {
        Stop-Process -Id $agentProc.Id -Force -ErrorAction SilentlyContinue
        Write-Ok "Agente Python encerrado (PID $($agentProc.Id))."
    }

    # Envia SIGTERM ao backend para graceful shutdown
    if ($null -ne $backendProc -and -not $backendProc.HasExited) {
        try {
            Invoke-RestMethod -Uri "http://localhost:$BackendPort/health" `
                -Method GET -TimeoutSec 2 -ErrorAction SilentlyContinue | Out-Null
            $backendProc.CloseMainWindow() | Out-Null
            $backendProc.WaitForExit(5000) | Out-Null
            if (-not $backendProc.HasExited) {
                Stop-Process -Id $backendProc.Id -Force -ErrorAction SilentlyContinue
            }
        } catch {
            Stop-Process -Id $backendProc.Id -Force -ErrorAction SilentlyContinue
        }
        Write-Ok "Backend Node.js encerrado (PID $($backendProc.Id))."
    }

    Write-Host ""
    Write-Ok "devCrow 1.1 — Orquestrador encerrado. Logs em '$LogDir\'."
}
