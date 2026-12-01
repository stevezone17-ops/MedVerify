<#
.SYNOPSIS
    MedVerify Comprehensive Environment & Connectivity Diagnostics
#>

$ErrorActionPreference = 'SilentlyContinue'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$BackendDir = Join-Path $ScriptDir 'backend'
$FrontendDir = Join-Path $ScriptDir 'frontend'
$LogsDir = Join-Path $ScriptDir 'logs'
if (-not (Test-Path $LogsDir)) { New-Item -ItemType Directory -Path $LogsDir -Force | Out-Null }

$failures = 0
function Report-Check {
    param([string]$Name, [string]$Status, [string]$Detail)
    $color = switch ($Status) {
        'PASS' { 'Green' }
        'WARN' { 'Yellow' }
        'FAIL' { 'Red'; $script:failures++ }
        default { 'Gray' }
    }
    Write-Host ("  [{0,-4}] {1,-32} {2}" -f $Status, $Name, $Detail) -ForegroundColor $color
}

Write-Host ''
Write-Host '=================================================================' -ForegroundColor Cyan
Write-Host '              MedVerify Platform Diagnostics                     ' -ForegroundColor Cyan
Write-Host '=================================================================' -ForegroundColor Cyan

# 1. Python
$pyCmd = Get-Command python -ErrorAction SilentlyContinue
if ($pyCmd) {
    $pyVer = (& $pyCmd.Source --version 2>&1)
    Report-Check 'Python Installation' 'PASS' "$pyVer ($($pyCmd.Source))"
} else {
    Report-Check 'Python Installation' 'FAIL' 'python not found on PATH'
}

# 2. Node.js
$nodeCmd = Get-Command node -ErrorAction SilentlyContinue
if ($nodeCmd) {
    $nodeVer = (& $nodeCmd.Source --version 2>&1)
    Report-Check 'Node.js Installation' 'PASS' "$nodeVer ($($nodeCmd.Source))"
} else {
    Report-Check 'Node.js Installation' 'FAIL' 'node not found on PATH'
}

# 3. Virtual Environment Integrity
$venvPy = Join-Path $BackendDir '.venv\Scripts\python.exe'
if (Test-Path $venvPy) {
    $venvVer = (& $venvPy --version 2>&1)
    if ($LASTEXITCODE -eq 0) {
        Report-Check 'Virtual Environment (.venv)' 'PASS' "$venvVer ($venvPy)"
    } else {
        Report-Check 'Virtual Environment (.venv)' 'FAIL' 'Corrupted python.exe in backend\.venv'
    }
} else {
    Report-Check 'Virtual Environment (.venv)' 'WARN' 'backend\.venv missing (will be auto-created by start.bat)'
}

# 4. Backend Dependencies
if (Test-Path $venvPy) {
    $null = & $venvPy -c "import fastapi, uvicorn, pymongo, pydantic, pydantic_settings, jose, passlib, dotenv" 2>&1
    if ($LASTEXITCODE -eq 0) {
        Report-Check 'Backend Dependencies' 'PASS' 'Core packages importable'
    } else {
        Report-Check 'Backend Dependencies' 'FAIL' 'Missing packages — run start.bat or pip install -r backend/requirements.txt'
    }
}

# 5. Frontend Dependencies
if (Test-Path (Join-Path $FrontendDir 'node_modules\.bin\vite.cmd')) {
    Report-Check 'Frontend Dependencies' 'PASS' 'node_modules/vite present'
} else {
    Report-Check 'Frontend Dependencies' 'WARN' 'node_modules missing (will be auto-installed by start.bat)'
}

# 6. Environment Configuration
$bEnv = Join-Path $BackendDir '.env'
$fEnv = Join-Path $FrontendDir '.env'
if ((Test-Path $bEnv) -and (Test-Path $fEnv)) {
    Report-Check 'Environment Configuration' 'PASS' 'backend/.env and frontend/.env present'
} else {
    Report-Check 'Environment Configuration' 'WARN' 'Missing .env file(s); start.bat initializes from .env.example'
}

# 7. Port Availability / Listeners
foreach ($p in @(8001, 5173, 27017)) {
    $c = Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction SilentlyContinue
    if ($c) {
        Report-Check "Port $p" 'PASS' "Listening (PID: $($c[0].OwningProcess))"
    } else {
        $st = if ($p -eq 27017) { 'WARN' } else { 'WARN' }
        Report-Check "Port $p" $st 'Not listening'
    }
}

# 8. Backend Health & Database Connectivity
try {
    $h = Invoke-RestMethod -Uri 'http://127.0.0.1:8001/health' -Method Get -TimeoutSec 3 -ErrorAction Stop
    Report-Check 'Backend Health (/health)' 'PASS' "status=$($h.status), version=$($h.version)"
    $dbSt = if ($h.database -eq 'connected') { 'PASS' } else { 'FAIL' }
    Report-Check 'Database Connectivity' $dbSt "database=$($h.database)"
} catch {
    Report-Check 'Backend Health (/health)' 'FAIL' 'Unreachable on http://127.0.0.1:8001'
    Report-Check 'Database Connectivity' 'WARN' 'Cannot verify via backend (backend offline)'
}

# 9. Frontend Connectivity
try {
    $f = Invoke-WebRequest -Uri 'http://127.0.0.1:5173/' -UseBasicParsing -TimeoutSec 3 -ErrorAction Stop
    Report-Check 'Frontend Connectivity' 'PASS' "HTTP $($f.StatusCode) on http://127.0.0.1:5173"
} catch {
    Report-Check 'Frontend Connectivity' 'FAIL' 'Unreachable on http://127.0.0.1:5173'
}

# 10. Authentication Service Availability
try {
    $null = Invoke-WebRequest -Uri 'http://127.0.0.1:8001/api/auth/me' -UseBasicParsing -TimeoutSec 3 -ErrorAction Stop
    Report-Check 'Auth Service (/api/auth/*)' 'PASS' 'Reachable'
} catch {
    $statusCode = $_.Exception.Response.StatusCode.value__
    if ($statusCode -eq 401 -or $statusCode -eq 403) {
        Report-Check 'Auth Service (/api/auth/*)' 'PASS' "Reachable (HTTP $statusCode without token)"
    } else {
        Report-Check 'Auth Service (/api/auth/*)' 'FAIL' 'Auth endpoint unreachable'
    }
}

Write-Host '=================================================================' -ForegroundColor Cyan
Write-Host ''
if ($failures -gt 0) { exit 1 } else { exit 0 }
