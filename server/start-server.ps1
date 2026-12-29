#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Archive = 'D:\iPhoneArchive',
    [int]$Port = 8787,
    [string]$BindAddress = '0.0.0.0'
)

$ErrorActionPreference = 'Stop'

$python = Get-Command python.exe -ErrorAction SilentlyContinue
if (-not $python) {
    throw 'Python 3 not found in PATH. Install Python 3.10 or newer.'
}

& $python.Source (Join-Path $PSScriptRoot 'photo_backup_server.py') `
    --archive $Archive `
    --host $BindAddress `
    --port $Port
