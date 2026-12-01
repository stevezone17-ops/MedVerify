<#
.SYNOPSIS
    MedVerify Safe Shutdown Script (Windows PowerShell)
.DESCRIPTION
    Safely stops only MedVerify-owned backend (port 8001) and frontend (port 5173) processes
    and cleans up child trees and PID files without touching unrelated processes.
#>

$ErrorActionPreference = 'SilentlyContinue'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$BackendDir = Join-Path $ScriptDir 'backend'
$FrontendDir = Join-Path $ScriptDir 'frontend'
$LogsDir = Join-Path $ScriptDir 'logs'
$StartupLog = Join-Path $LogsDir 'startup.log'
$BackendPidFile = Join-Path $LogsDir 'backend.pid'
$FrontendPidFile = Join-Path $LogsDir 'frontend.pid'

function Write-StopLog {
    param([string]$Message, [ConsoleColor]$Color = [ConsoleColor]::Gray)
    $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    if (Test-Path $LogsDir) {
        Add-Content -Path $StartupLog -Value "[$ts] [STOP] $Message" -Encoding UTF8 -ErrorAction SilentlyContinue
    }
    Write-Host $Message -ForegroundColor $Color
}

function Get-ProcessCmd {
    param([int]$ProcessId)
    try {
        $cim = Get-CimInstance Win32_Process -Filter "ProcessId = $ProcessId" -ErrorAction SilentlyContinue
        if ($cim) { return [string]$cim.CommandLine }
    } catch {}
    return ''
}

function Test-IsMedVerifyProcess {
    param([int]$ProcessId, [string]$Role)
    $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $p) { return $false }
    $cmd = Get-ProcessCmd -ProcessId $ProcessId
    if ($Role -eq 'backend') {
        return ($p.ProcessName -like '*python*' -or $p.ProcessName -like '*uvicorn*') -and
               ($cmd -like '*app.main:app*' -or $cmd -like "*$BackendDir*" -or $cmd -like '*8001*')
    }
    if ($Role -eq 'frontend') {
        return ($p.ProcessName -like '*node*' -or $p.ProcessName -like '*cmd*') -and
               ($cmd -like "*$FrontendDir*" -or $cmd -like '*counterfeit_medicine_verification_md*')
    }
    return $false
}

function Stop-ProcessTreeSafely {
    param([int]$ProcessId, [string]$Label)
    Write-StopLog "  Stopping $Label (PID: $ProcessId)..." Yellow
    & taskkill /PID $ProcessId /T /F 2>&1 | Out-Null
    Start-Sleep -Milliseconds 500
}

Write-Host ''
Write-Host '=================================================================' -ForegroundColor Cyan
Write-Host '         MedVerify v1.0 - Safe Service Shutdown                  ' -ForegroundColor Cyan
Write-Host '=================================================================' -ForegroundColor Cyan

# 1. Stop PID-tracked processes if they still belong to MedVerify
foreach ($entry in @(
    @{ File = $BackendPidFile; Role = 'backend'; Label = 'MedVerify Backend' },
    @{ File = $FrontendPidFile; Role = 'frontend'; Label = 'MedVerify Frontend' }
)) {
    if (Test-Path $entry.File) {
        $rawPid = (Get-Content -Path $entry.File -Raw -ErrorAction SilentlyContinue)
        if ($rawPid -and ($rawPid.Trim() -match '^\d+$')) {
            $pidVal = [int]$rawPid.Trim()
            if (Test-IsMedVerifyProcess -ProcessId $pidVal -Role $entry.Role) {
                Stop-ProcessTreeSafely -ProcessId $pidVal -Label $entry.Label
            }
        }
        Remove-Item -Path $entry.File -Force -ErrorAction SilentlyContinue
    }
}

# 2. Inspect ports 8001 and 5173 for any remaining MedVerify listeners
foreach ($portInfo in @(
    @{ Port = 8001; Role = 'backend'; Label = 'MedVerify Backend (8001)' },
    @{ Port = 5173; Role = 'frontend'; Label = 'MedVerify Frontend (5173)' }
)) {
    $conns = Get-NetTCPConnection -LocalPort $portInfo.Port -State Listen -ErrorAction SilentlyContinue
    if ($conns) {
        $pids = $conns | Select-Object -ExpandProperty OwningProcess -Unique
        foreach ($pId in $pids) {
            if ($pId -gt 0) {
                if (Test-IsMedVerifyProcess -ProcessId $pId -Role $portInfo.Role) {
                    Stop-ProcessTreeSafely -ProcessId $pId -Label $portInfo.Label
                } else {
                    $proc = Get-Process -Id $pId -ErrorAction SilentlyContinue
                    Write-StopLog "  [SKIP] Port $($portInfo.Port) PID $pId ($($proc.ProcessName)) is not owned by MedVerify." DarkYellow
                }
            }
        }
    } else {
        Write-StopLog "  [OK] Port $($portInfo.Port) is clear." Green
    }
}

Write-Host ''
Write-StopLog 'MedVerify shutdown complete.' Green
Write-Host ''
exit 0
