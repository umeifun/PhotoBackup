#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Config = 'D:\iPhoneArchive\_server\minio.json',
    [string]$LocalDir = 'D:\iPhoneArchive\library',
    [int]$Port = 8899
)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$logDirectory = Join-Path $projectRoot 'logs'
New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
$logFile = Join-Path $logDirectory 'gallery-startup.log'

function Write-GalleryStartupLog([string]$Message) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -LiteralPath $logFile -Value $line
}

try {
    $listener = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    if ($listener) {
        Write-GalleryStartupLog "Gallery already listening on port $Port"
        exit 0
    }
}
catch {
    # Let the Python process decide whether the port is free.
}

$python = Get-Command python.exe -ErrorAction SilentlyContinue
if (-not $python) {
    Write-GalleryStartupLog 'python.exe not found in PATH'
    exit 1
}

$script = Join-Path $PSScriptRoot 'minio_gallery.py'
$stdout = Join-Path $logDirectory 'gallery.out.log'
$stderr = Join-Path $logDirectory 'gallery.err.log'

try {
    $process = Start-Process -FilePath $python.Source -ArgumentList @(
        '-u', $script,
        '--config', $Config,
        '--local-dir', $LocalDir,
        '--port', $Port
    ) -WindowStyle Hidden -RedirectStandardOutput $stdout -RedirectStandardError $stderr -PassThru
    Write-GalleryStartupLog "Started gallery pid=$($process.Id)"
}
catch {
    Write-GalleryStartupLog ("Failed to start gallery: " + $_.Exception.Message)
    exit 1
}
