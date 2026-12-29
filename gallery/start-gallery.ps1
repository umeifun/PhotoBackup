#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Config = 'D:\iPhoneArchive\_server\minio.json',
    [string]$LocalDir = 'D:\iPhoneArchive\library',
    [int]$Port = 8899,
    [switch]$NoOpen
)

$ErrorActionPreference = 'Stop'
$python = Get-Command python.exe -ErrorAction SilentlyContinue
if (-not $python) {
    throw 'Python 3 not found in PATH.'
}

$arguments = @(
    (Join-Path $PSScriptRoot 'minio_gallery.py'),
    '--config', $Config,
    '--local-dir', $LocalDir,
    '--port', $Port
)
if (-not $NoOpen) {
    $arguments += '--open'
}

& $python.Source @arguments
