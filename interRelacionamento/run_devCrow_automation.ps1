# ===========================================================================
# run_devCrow_automation.ps1
# Stable local orchestrator for devCrow 1.1
# - Backend: Node.js server.js
# - Agent:   Python automator.py
# - Database: PostgreSQL in Docker Desktop (localhost:5433)
# ===========================================================================

[CmdletBinding()]
param(
    [string] $SessionId      = [System.Guid]::NewGuid().ToString(),
    [string] $TargetsFile    = ".\\targets.json",
    [string] $Browser        = "chrome",
    [switch] $HeadlessMode,
    [switch] $SkipDepsCheck,
    [int]    $BackendPort    = 3000,
    [int]    $BackendWaitSec = 20,
    [string] $VenvDir        = ".venv",
    [string] $LogDir         = ".\\logs"
)

$ErrorActionPreference = "Stop"

function Write-Step { param([string]$Msg) Write-Host "[STEP] $Msg" -ForegroundColor Cyan }
function Write-Ok   { param([string]$Msg) Write-Host "[OK]   $Msg" -ForegroundColor Green }
function Write-Warn { param([string]$Msg) Write-Host "[WARN] $Msg" -ForegroundColor Yellow }
function Write-Fail { param([string]$Msg) Write-Host "[FAIL] $Msg" -ForegroundColor Red; exit 1 }
function Write-Info { param([string]$Msg) Write-Host "[INFO] $Msg" -ForegroundColor Magenta }

function Test-BackendHealth {
    param([int]$Port)
    try {
        $r = Invoke-WebRequest -Uri "http://localhost:$Port/health" -UseBasicParsing -TimeoutSec 3
        return ($r.StatusCode -eq 200)
    } catch {
        return $false
    }
}

function Wait-BackendReady {
    param([int]$Port, [int]$MaxSeconds = 20)
    $attempts = [Math]::Max(1, $MaxSeconds * 2)
    for ($i = 1; $i -le $attempts; $i++) {
        if (Test-BackendHealth -Port $Port) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

Write-Host "================================================="
Write-Host "devCrow 1.1 - Orquestrador (Docker Desktop)"
Write-Host "================================================="
Write-Info "Session-ID : $SessionId"
Write-Info "Targets    : $TargetsFile"
Write-Info "Browser    : $Browser$(if ($HeadlessMode) { ' (headless)' })"
Write-Info "Backend    : http://localhost:$BackendPort"
Write-Host ""

Write-Step "Validating prerequisites"
if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Write-Fail "node not found in PATH" }
if (-not (Get-Command npm -ErrorAction SilentlyContinue)) { Write-Fail "npm not found in PATH" }
if (-not (Get-Command python -ErrorAction SilentlyContinue)) { Write-Fail "python not found in PATH" }
Write-Ok "Node: $((node --version))"
Write-Ok "Python: $((python --version 2>&1))"

if (-not (Test-Path $LogDir)) {
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
}
$timestamp      = Get-Date -Format "yyyyMMdd_HHmmss"
$backendLogFile = "$LogDir\\backend_${timestamp}.log"
$backendErrFile = "$LogDir\\backend_err_${timestamp}.log"
$agentLogFile   = "$LogDir\\automator_${timestamp}.log"
$agentErrFile   = "$LogDir\\automator_err_${timestamp}.log"

if (-not $SkipDepsCheck) {
    Write-Step "Checking Node dependencies"
    if (-not (Test-Path ".\\node_modules")) {
        Write-Warn "node_modules missing, running npm install"
        npm install
        if ($LASTEXITCODE -ne 0) { Write-Fail "npm install failed" }
    } else {
        Write-Ok "node_modules present"
    }
}

$pythonExe = "python"
$venvPython = Join-Path $VenvDir "Scripts\\python.exe"
if (Test-Path $venvPython) {
    $pythonExe = $venvPython
}

if (-not (Test-Path $TargetsFile)) {
    Write-Fail "targets file not found: $TargetsFile"
}

# Docker Desktop DB defaults (pg-devcrow-5433)
$env:NODE_ENV = "development"
$env:PORT = "$BackendPort"
$env:LOG_LEVEL = "info"
$env:GATILHO_77_THRESHOLD = "77"
$env:MONITOR_INTERVAL_MS = "15000"
$env:DB_HOST = "localhost"
$env:DB_PORT = "5433"
$env:DB_NAME = "devcrow_db"
$env:DB_USER = "postgres"
$env:DB_PASSWORD = "77falhas"
$env:DB_SSL = "false"

$backendStartedByScript = $false
$backendProc = $null

Write-Step "Starting backend"
if (Test-BackendHealth -Port $BackendPort) {
    Write-Ok "Backend already running on port $BackendPort"
} else {
    $backendProc = Start-Process -FilePath "node" -ArgumentList "server.js" -RedirectStandardOutput $backendLogFile -RedirectStandardError $backendErrFile -NoNewWindow -PassThru
    $backendStartedByScript = $true
    Write-Info "Backend PID: $($backendProc.Id)"
    if (-not (Wait-BackendReady -Port $BackendPort -MaxSeconds $BackendWaitSec)) {
        Write-Fail "Backend did not become healthy. Check: $backendLogFile and $backendErrFile"
    }
    Write-Ok "Backend is healthy"
}

Write-Step "Starting python agent"
$agentArgs = @(
    "automator.py",
    "--targets", $TargetsFile,
    "--session-id", $SessionId,
    "--browser", $Browser
)
if ($HeadlessMode) { $agentArgs += "--headless" }

$env:SESSION_ID = $SessionId
$env:BACKEND_BASE_URL = "http://localhost:$BackendPort"
$env:SOCKET_URL = "http://localhost:$BackendPort"
$env:BOT_VERSION = "devCrow/1.1"
$env:SCREENSHOT_DIR = ".\\artifacts\\screenshots"

Write-Info "Running agent in foreground"
Write-Info "Backend log: $backendLogFile"
Write-Info "Agent log  : $agentLogFile"
Write-Host ""

try {
    & $pythonExe @agentArgs 1> $agentLogFile 2> $agentErrFile
    $agentExitCode = $LASTEXITCODE

    if ($agentExitCode -eq 0) {
        Write-Ok "Agent finished with exit code 0"
    } else {
        Write-Warn "Agent finished with exit code $agentExitCode"
    }
}
finally {
    if ($backendStartedByScript -and $null -ne $backendProc -and -not $backendProc.HasExited) {
        Stop-Process -Id $backendProc.Id -Force -ErrorAction SilentlyContinue
        Write-Ok "Backend stopped (PID $($backendProc.Id))"
    }

    Write-Info "Done. Logs are in $LogDir"
}
