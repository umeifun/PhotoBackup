#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Archive = 'D:\iPhoneArchive',
    [int]$Port = 8787,
    [string]$BindAddress = '0.0.0.0'
)

$ErrorActionPreference = 'Stop'
$logDirectory = Join-Path (Split-Path -Parent $PSScriptRoot) 'logs'
New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
$logFile = Join-Path $logDirectory 'startup.log'

function Write-StartupLog([string]$Message) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -LiteralPath $logFile -Value $line
}

try {
    $listener = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    if ($listener) {
        Write-StartupLog "Server already listening on port $Port"
        exit 0
    }
}
catch {
    # If the cmdlet is unavailable, let the Python process decide whether the port is free.
}

$python = Get-Command python.exe -ErrorAction SilentlyContinue
if (-not $python) {
    Write-StartupLog 'python.exe not found in PATH'
    exit 1
}

$server = Join-Path $PSScriptRoot 'photo_backup_server.py'
$stdout = Join-Path $logDirectory 'server.out.log'
$stderr = Join-Path $logDirectory 'server.err.log'

try {
    $process = Start-Process -FilePath $python.Source -ArgumentList @(
        '-u',
        $server,
        '--archive', $Archive,
        '--host', $BindAddress,
        '--port', $Port
    ) -WindowStyle Hidden -RedirectStandardOutput $stdout -RedirectStandardError $stderr -PassThru
    Write-StartupLog "Started server pid=$($process.Id)"
}
catch {
    Write-StartupLog ("Failed to start server: " + $_.Exception.Message)
    exit 1
}
