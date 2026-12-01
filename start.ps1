<#
.SYNOPSIS
    MedVerify Automated Single-Command Startup Script (Windows PowerShell)
.DESCRIPTION
    Idempotently prepares environments, verifies dependencies, starts the FastAPI backend
    (http://127.0.0.1:8001) and Vite frontend (http://127.0.0.1:5173), verifies health and
    readiness, and opens the default browser. Safe for paths with spaces/parentheses and
    independent of the caller's current working directory.
#>

param(
    [int]$BackendTimeoutSeconds = 45,
    [int]$FrontendTimeoutSeconds = 30,
    [switch]$NoBrowser,
    [switch]$RecreateVenv
)

$ErrorActionPreference = 'Stop'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$BackendDir = Join-Path $ScriptDir 'backend'
$FrontendDir = Join-Path $ScriptDir 'frontend'
$LogsDir = Join-Path $ScriptDir 'logs'
$StartupLog = Join-Path $LogsDir 'startup.log'
$BackendLog = Join-Path $LogsDir 'backend.log'
$BackendErrLog = Join-Path $LogsDir 'backend.err.log'
$FrontendLog = Join-Path $LogsDir 'frontend.log'
$FrontendErrLog = Join-Path $LogsDir 'frontend.err.log'
$BackendPidFile = Join-Path $LogsDir 'backend.pid'
$FrontendPidFile = Join-Path $LogsDir 'frontend.pid'

if (-not (Test-Path $LogsDir)) {
    New-Item -ItemType Directory -Path $LogsDir -Force | Out-Null
}

function Write-Log {
    param(
        [string]$Message,
        [string]$Level = 'INFO',
        [ConsoleColor]$Color = [ConsoleColor]::Gray
    )
    $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $entry = "[$ts] [$Level] $Message"
    Add-Content -Path $StartupLog -Value $entry -Encoding UTF8 -ErrorAction SilentlyContinue
    Write-Host $Message -ForegroundColor $Color
}

function Get-ProcessCommandLine {
    param([int]$ProcessId)
    try {
        $cim = Get-CimInstance Win32_Process -Filter "ProcessId = $ProcessId" -ErrorAction SilentlyContinue
        if ($cim) { return [string]$cim.CommandLine }
    } catch {}
    return ''
}

function Test-VenvValid {
    param([string]$VenvPath)
    $pyExe = Join-Path $VenvPath 'Scripts\python.exe'
    $cfgFile = Join-Path $VenvPath 'pyvenv.cfg'
    if (-not (Test-Path $pyExe) -or -not (Test-Path $cfgFile)) {
        return $false
    }
    try {
        $verOut = & $pyExe --version 2>&1
        if ($LASTEXITCODE -ne 0) { return $false }
        $null = & $pyExe -c "import sys; assert sys.version_info >= (3, 10)" 2>&1
        if ($LASTEXITCODE -ne 0) { return $false }
        return $true
    } catch {
        return $false
    }
}

function Test-BackendDependencies {
    param([string]$PythonExe, [string]$RequirementsFile, [string]$MarkerFile)
    if (-not (Test-Path $RequirementsFile)) { return $true }
    $currentHash = (Get-FileHash -Path $RequirementsFile -Algorithm SHA256).Hash
    if (Test-Path $MarkerFile) {
        $savedHash = (Get-Content -Path $MarkerFile -Raw -ErrorAction SilentlyContinue)
        if ($savedHash -and $savedHash.Trim() -eq $currentHash) {
            # Fast import smoke check for critical packages
            $null = & $PythonExe -c "import fastapi, uvicorn, pymongo, pydantic, pydantic_settings, jose, passlib, dotenv" 2>&1
            if ($LASTEXITCODE -eq 0) {
                return $true
            }
        }
    }
    return $false
}

Write-Log '' 'INFO' White
Write-Log '=================================================================' 'INFO' Cyan
Write-Log '         MedVerify v1.0 - Automated Platform Startup             ' 'INFO' Cyan
Write-Log '=================================================================' 'INFO' Cyan
Write-Log "Project Root : $ScriptDir" 'INFO' DarkGray
Write-Log "Log Directory: $LogsDir" 'INFO' DarkGray
Write-Log '' 'INFO' White

# ---------------------------------------------------------------------------
# 1. Verify Project Structure
# ---------------------------------------------------------------------------
Write-Log '[1/8] Verifying project directories...' 'INFO' Yellow
if (-not (Test-Path $BackendDir)) {
    Write-Log "  [ERROR] Backend directory not found: $BackendDir" 'ERROR' Red
    exit 1
}
if (-not (Test-Path $FrontendDir)) {
    Write-Log "  [ERROR] Frontend directory not found: $FrontendDir" 'ERROR' Red
    exit 1
}
Write-Log '  [OK] Project directories verified.' 'INFO' Green

# ---------------------------------------------------------------------------
# 2. Verify System Python & Node.js
# ---------------------------------------------------------------------------
Write-Log '' 'INFO' White
Write-Log '[2/8] Checking Python and Node.js runtimes...' 'INFO' Yellow

$systemPython = $null
foreach ($cand in @('python', 'py')) {
    $cmd = Get-Command $cand -ErrorAction SilentlyContinue
    if ($cmd) {
        try {
            $null = & $cmd.Source -c "import sys; assert sys.version_info >= (3, 10)" 2>&1
            if ($LASTEXITCODE -eq 0) {
                $systemPython = $cmd.Source
                $pyVer = (& $systemPython --version 2>&1)
                Write-Log "  [OK] System Python: $pyVer ($systemPython)" 'INFO' Green
                break
            }
        } catch {}
    }
}
if (-not $systemPython) {
    Write-Log '  [ERROR] Python 3.10+ is required but was not found on PATH.' 'ERROR' Red
    exit 1
}

$nodeCmd = Get-Command node -ErrorAction SilentlyContinue
$npmCmdObj = Get-Command npm.cmd -ErrorAction SilentlyContinue
if (-not $npmCmdObj) { $npmCmdObj = Get-Command npm -ErrorAction SilentlyContinue }
if (-not $nodeCmd -or -not $npmCmdObj) {
    Write-Log '  [ERROR] Node.js and npm are required but were not found on PATH.' 'ERROR' Red
    exit 1
}
$npmCmd = $npmCmdObj.Source
$nodeVer = (& $nodeCmd.Source --version 2>&1)
Write-Log "  [OK] Node.js: $nodeVer ($($nodeCmd.Source))" 'INFO' Green

# ---------------------------------------------------------------------------
# 3. Validate Environment Files (.env)
# ---------------------------------------------------------------------------
Write-Log '' 'INFO' White
Write-Log '[3/8] Validating environment configuration...' 'INFO' Yellow

$backendEnv = Join-Path $BackendDir '.env'
$backendEnvExample = Join-Path $BackendDir '.env.example'
if (-not (Test-Path $backendEnv)) {
    if (Test-Path $backendEnvExample) {
        Copy-Item -Path $backendEnvExample -Destination $backendEnv
        Write-Log '  [INIT] Created backend/.env from backend/.env.example' 'WARN' DarkYellow
    } else {
        Write-Log '  [ERROR] Neither backend/.env nor backend/.env.example exists.' 'ERROR' Red
        exit 1
    }
} else {
    Write-Log '  [OK] backend/.env present.' 'INFO' Green
}

$frontendEnv = Join-Path $FrontendDir '.env'
$frontendEnvExample = Join-Path $FrontendDir '.env.example'
if (-not (Test-Path $frontendEnv)) {
    if (Test-Path $frontendEnvExample) {
        Copy-Item -Path $frontendEnvExample -Destination $frontendEnv
        Write-Log '  [INIT] Created frontend/.env from frontend/.env.example' 'WARN' DarkYellow
    } else {
        Set-Content -Path $frontendEnv -Value "VITE_API_URL=" -Encoding UTF8
        Write-Log '  [INIT] Created default frontend/.env (Vite proxy mode).' 'WARN' DarkYellow
    }
} else {
    Write-Log '  [OK] frontend/.env present.' 'INFO' Green
}

# ---------------------------------------------------------------------------
# 4. Automatic Python Virtual Environment Management (Direct python.exe)
# ---------------------------------------------------------------------------
Write-Log '' 'INFO' White
Write-Log '[4/8] Managing Python virtual environment...' 'INFO' Yellow

$primaryVenv = Join-Path $BackendDir '.venv'
$candidateVenvs = @(
    $primaryVenv,
    (Join-Path $BackendDir 'venv'),
    (Join-Path $ScriptDir '.venv-backend')
)

$selectedVenv = $null
if (-not $RecreateVenv) {
    foreach ($venvCand in $candidateVenvs) {
        if (Test-Path $venvCand) {
            if (Test-VenvValid -VenvPath $venvCand) {
                $selectedVenv = $venvCand
                Write-Log "  [OK] Valid virtual environment found: $selectedVenv" 'INFO' Green
                break
            } else {
                Write-Log "  [WARN] Corrupted or incompatible virtual environment at: $venvCand" 'WARN' DarkYellow
            }
        }
    }
}

if (-not $selectedVenv) {
    if (Test-Path $primaryVenv) {
        Write-Log "  [REPAIR] Removing invalid virtual environment at $primaryVenv..." 'WARN' Yellow
        Remove-Item -Path $primaryVenv -Recurse -Force -ErrorAction SilentlyContinue
    }
    Write-Log "  [CREATE] Creating Python virtual environment at $primaryVenv..." 'INFO' Cyan
    & $systemPython -m venv "$primaryVenv"
    if ($LASTEXITCODE -ne 0 -or -not (Test-VenvValid -VenvPath $primaryVenv)) {
        Write-Log "  [ERROR] Failed to create a valid virtual environment at $primaryVenv." 'ERROR' Red
        exit 1
    }
    $selectedVenv = $primaryVenv
    Write-Log "  [OK] Created virtual environment: $selectedVenv" 'INFO' Green
}

$venvPython = Join-Path $selectedVenv 'Scripts\python.exe'
$requirementsFile = Join-Path $BackendDir 'requirements.txt'
$reqMarkerFile = Join-Path $selectedVenv '.requirements.sha256'

if (Test-BackendDependencies -PythonExe $venvPython -RequirementsFile $requirementsFile -MarkerFile $reqMarkerFile) {
    Write-Log '  [OK] Backend Python dependencies verified (up to date).' 'INFO' Green
} else {
    Write-Log '  [INSTALL] Installing missing backend dependencies from requirements.txt...' 'INFO' Cyan
    & $venvPython -m pip install --upgrade pip --quiet
    & $venvPython -m pip install -r "$requirementsFile"
    if ($LASTEXITCODE -ne 0) {
        Write-Log '  [ERROR] Failed to install backend dependencies. Check network or requirements.txt.' 'ERROR' Red
        exit 1
    }
    $hash = (Get-FileHash -Path $requirementsFile -Algorithm SHA256).Hash
    Set-Content -Path $reqMarkerFile -Value $hash -Encoding UTF8
    Write-Log '  [OK] Backend dependencies installed.' 'INFO' Green
}

# ---------------------------------------------------------------------------
# 5. Frontend Dependencies & Database Pre-Check
# ---------------------------------------------------------------------------
Write-Log '' 'INFO' White
Write-Log '[5/8] Checking frontend dependencies and database...' 'INFO' Yellow

$viteBin = Join-Path $FrontendDir 'node_modules\.bin\vite.cmd'
if (-not (Test-Path $viteBin)) {
    Write-Log '  [INSTALL] Installing frontend dependencies (npm install)...' 'INFO' Cyan
    Push-Location $FrontendDir
    try {
        & $npmCmd install
        if ($LASTEXITCODE -ne 0) {
            Write-Log '  [ERROR] npm install failed in frontend directory.' 'ERROR' Red
            exit 1
        }
    } finally {
        Pop-Location
    }
    Write-Log '  [OK] Frontend dependencies installed.' 'INFO' Green
} else {
    Write-Log '  [OK] Frontend node_modules verified.' 'INFO' Green
}

# Quick MongoDB check (if configured for mongodb)
$envContent = Get-Content -Path $backendEnv -Raw -ErrorAction SilentlyContinue
if ($envContent -match 'DATABASE_BACKEND\s*=\s*mongodb') {
    $mongoConn = Get-NetTCPConnection -LocalPort 27017 -State Listen -ErrorAction SilentlyContinue
    if ($mongoConn) {
        Write-Log '  [OK] MongoDB is listening on port 27017.' 'INFO' Green
    } else {
        Write-Log '  [WARN] MongoDB is not listening on port 27017. Backend will start in degraded mode and auto-reconnect when MongoDB is available.' 'WARN' DarkYellow
    }
}

# ---------------------------------------------------------------------------
# 6. Backend Port 8001 Check & Startup
# ---------------------------------------------------------------------------
Write-Log '' 'INFO' White
Write-Log '[6/8] Starting MedVerify Backend (http://127.0.0.1:8001)...' 'INFO' Yellow

$backendRunning = $false
$conn8001 = Get-NetTCPConnection -LocalPort 8001 -State Listen -ErrorAction SilentlyContinue
if ($conn8001) {
    $ownerPid = $conn8001[0].OwningProcess
    $cmdLine = Get-ProcessCommandLine -ProcessId $ownerPid
    try {
        $live = Invoke-RestMethod -Uri 'http://127.0.0.1:8001/health/live' -Method Get -TimeoutSec 3 -ErrorAction Stop
        if ($live.service -eq 'medverify-api') {
            Write-Log "  [OK] MedVerify backend already running (PID: $ownerPid, Uptime: $($live.uptime_seconds)s). Reusing." 'INFO' Green
            Set-Content -Path $BackendPidFile -Value "$ownerPid" -Encoding UTF8
            $backendRunning = $true
        } else {
            Write-Log "  [ERROR] Port 8001 is occupied by another service '$($live.service)' (PID: $ownerPid). Not terminating unrelated process." 'ERROR' Red
            exit 1
        }
    } catch {
        $proc = Get-Process -Id $ownerPid -ErrorAction SilentlyContinue
        Write-Log "  [ERROR] Port 8001 is occupied by an unrelated process: $($proc.ProcessName) (PID: $ownerPid, Cmd: $cmdLine)." 'ERROR' Red
        Write-Log '          Free port 8001 or run .\stop.bat if it is a stale MedVerify instance.' 'ERROR' Yellow
        exit 1
    }
}

if (-not $backendRunning) {
    $uvicornArgs = @(
        '-m', 'uvicorn', 'app.main:app',
        '--app-dir', "`"$BackendDir`"",
        '--host', '127.0.0.1',
        '--port', '8001'
    )
    $backendProc = Start-Process -FilePath $venvPython `
        -ArgumentList $uvicornArgs `
        -WorkingDirectory $BackendDir `
        -RedirectStandardOutput $BackendLog `
        -RedirectStandardError $BackendErrLog `
        -WindowStyle Hidden `
        -PassThru

    Set-Content -Path $BackendPidFile -Value "$($backendProc.Id)" -Encoding UTF8
    Write-Log "  Backend process launched (PID: $($backendProc.Id)). Waiting for /health/live..." 'INFO' Cyan

    $deadline = (Get-Date).AddSeconds($BackendTimeoutSeconds)
    $backendLive = $false
    while ((Get-Date) -lt $deadline) {
        if ($backendProc.HasExited) {
            Write-Log "  [ERROR] Backend process exited prematurely with code $($backendProc.ExitCode)." 'ERROR' Red
            Write-Log "          Inspect $BackendErrLog and $BackendLog" 'ERROR' Yellow
            exit 1
        }
        try {
            $liveResp = Invoke-RestMethod -Uri 'http://127.0.0.1:8001/health/live' -Method Get -TimeoutSec 2 -ErrorAction Stop
            if ($liveResp.status -eq 'alive' -and $liveResp.service -eq 'medverify-api') {
                $backendLive = $true
                break
            }
        } catch {}
        Start-Sleep -Milliseconds 600
    }

    if (-not $backendLive) {
        Write-Log "  [ERROR] Backend did not become live within $BackendTimeoutSeconds seconds. Check $BackendErrLog." 'ERROR' Red
        exit 1
    }
    Write-Log '  [OK] Backend liveness confirmed on http://127.0.0.1:8001' 'INFO' Green
}

# Verify deep readiness
try {
    $readyResp = Invoke-RestMethod -Uri 'http://127.0.0.1:8001/health/ready' -Method Get -TimeoutSec 4 -ErrorAction Stop
    Write-Log "  [OK] Backend readiness: $($readyResp.status.ToUpper()) | DB: $($readyResp.database.status) ($($readyResp.database.latency_ms)ms)" 'INFO' Green
} catch {
    Write-Log '  [WARN] Backend is live, but /health/ready reported degraded/unready (database may be offline).' 'WARN' DarkYellow
}

# ---------------------------------------------------------------------------
# 7. Frontend Port 5173 Check & Startup (Only after backend is live)
# ---------------------------------------------------------------------------
Write-Log '' 'INFO' White
Write-Log '[7/8] Starting MedVerify Frontend (http://127.0.0.1:5173)...' 'INFO' Yellow

$frontendRunning = $false
$conn5173 = Get-NetTCPConnection -LocalPort 5173 -State Listen -ErrorAction SilentlyContinue | Where-Object { $_.LocalAddress -eq '127.0.0.1' -or $_.LocalAddress -eq '0.0.0.0' -or $_.LocalAddress -eq '::' }
if ($conn5173) {
    $isMedVerifyFrontend = $false
    foreach ($c in $conn5173) {
        $fPid = $c.OwningProcess
        $fCmd = Get-ProcessCommandLine -ProcessId $fPid
        if ($fCmd -and ($fCmd -like "*$FrontendDir*" -or $fCmd -like '*counterfeit_medicine_verification_md*')) {
            Write-Log "  [OK] MedVerify frontend already running (PID: $fPid). Reusing." 'INFO' Green
            Set-Content -Path $FrontendPidFile -Value "$fPid" -Encoding UTF8
            $isMedVerifyFrontend = $true
            $frontendRunning = $true
            break
        }
    }
    if (-not $isMedVerifyFrontend) {
        $otherPid = $conn5173[0].OwningProcess
        $otherCmd = Get-ProcessCommandLine -ProcessId $otherPid
        Write-Log "  [ERROR] Port 5173 is occupied by an unrelated process (PID: $otherPid, Cmd: $otherCmd)." 'ERROR' Red
        Write-Log '          Stop that process before starting MedVerify frontend so port 5173 is not hijacked.' 'ERROR' Yellow
        exit 1
    }
}

if (-not $frontendRunning) {
    $frontendProc = Start-Process -FilePath $npmCmd `
        -ArgumentList 'run', 'dev', '--', '--host', '127.0.0.1', '--port', '5173' `
        -WorkingDirectory $FrontendDir `
        -RedirectStandardOutput $FrontendLog `
        -RedirectStandardError $FrontendErrLog `
        -WindowStyle Hidden `
        -PassThru

    Set-Content -Path $FrontendPidFile -Value "$($frontendProc.Id)" -Encoding UTF8
    Write-Log "  Frontend process launched (PID: $($frontendProc.Id)). Waiting for http://127.0.0.1:5173..." 'INFO' Cyan

    $fDeadline = (Get-Date).AddSeconds($FrontendTimeoutSeconds)
    $frontendUp = $false
    while ((Get-Date) -lt $fDeadline) {
        if ($frontendProc.HasExited) {
            Write-Log "  [ERROR] Frontend process exited prematurely with code $($frontendProc.ExitCode). Check $FrontendErrLog." 'ERROR' Red
            exit 1
        }
        try {
            $fResp = Invoke-WebRequest -Uri 'http://127.0.0.1:5173/' -UseBasicParsing -TimeoutSec 2 -ErrorAction Stop
            if ($fResp.StatusCode -eq 200) {
                $frontendUp = $true
                break
            }
        } catch {}
        Start-Sleep -Milliseconds 600
    }

    if (-not $frontendUp) {
        Write-Log "  [ERROR] Frontend did not respond within $FrontendTimeoutSeconds seconds. Check $FrontendLog." 'ERROR' Red
        exit 1
    }
    Write-Log '  [OK] Frontend verified at http://127.0.0.1:5173' 'INFO' Green
}

# ---------------------------------------------------------------------------
# 8. Open Browser & Summary
# ---------------------------------------------------------------------------
Write-Log '' 'INFO' White
Write-Log '[8/8] Finalizing startup...' 'INFO' Yellow
if (-not $NoBrowser) {
    try {
        Start-Process 'http://127.0.0.1:5173'
        Write-Log '  [OK] Opened http://127.0.0.1:5173 in default browser.' 'INFO' Green
    } catch {
        Write-Log '  [WARN] Could not launch browser automatically. Open http://127.0.0.1:5173 manually.' 'WARN' DarkYellow
    }
}

Write-Log '' 'INFO' White
Write-Log '=================================================================' 'INFO' Cyan
Write-Log '              MedVerify Platform Ready & Online                  ' 'INFO' Green
Write-Log '=================================================================' 'INFO' Cyan
Write-Log '  Frontend Application : http://127.0.0.1:5173' 'INFO' White
Write-Log '  Backend API Server   : http://127.0.0.1:8001' 'INFO' White
Write-Log '  Health Liveness      : http://127.0.0.1:8001/health/live' 'INFO' White
Write-Log '  Health Readiness     : http://127.0.0.1:8001/health/ready' 'INFO' White
Write-Log '  API Docs             : http://127.0.0.1:8001/docs' 'INFO' White
Write-Log '  Logs                 : logs\startup.log, logs\backend.log, logs\frontend.log' 'INFO' DarkGray
Write-Log '  Stop Services        : .\stop.bat' 'INFO' DarkGray
Write-Log '=================================================================' 'INFO' Cyan
exit 0
