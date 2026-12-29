#Requires -Version 5.1
<#
.SYNOPSIS
Installs a Startup shortcut that launches the photo backup server at logon.

.DESCRIPTION
The server checks MinIO on every start, restores missing local files from
MinIO, then keeps accepting uploads. The launcher is idempotent: it exits if
port 8787 is already listening.
#>
[CmdletBinding()]
param(
    [switch]$NoStart
)

$ErrorActionPreference = 'Stop'

$projectRoot = Split-Path -Parent $PSScriptRoot
$launcher = Join-Path $projectRoot 'server\start-server-background.ps1'
if (-not (Test-Path -LiteralPath $launcher)) {
    throw "Launcher not found: $launcher"
}

$startupDirectory = [Environment]::GetFolderPath('Startup')
if (-not $startupDirectory) {
    throw 'Could not resolve the Windows Startup folder.'
}
New-Item -ItemType Directory -Path $startupDirectory -Force | Out-Null
$shortcutPath = Join-Path $startupDirectory 'PhotoBackupServer.lnk'

$powerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($shortcutPath)
$shortcut.TargetPath = $powerShell
$shortcut.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$launcher`""
$shortcut.WorkingDirectory = $projectRoot
$shortcut.WindowStyle = 7
$shortcut.Description = 'Start the PhotoBackup server and sync with MinIO at logon'
$shortcut.Save()

Write-Host "Installed startup shortcut: $shortcutPath"

$galleryLauncher = Join-Path $projectRoot 'gallery\start-gallery-background.ps1'
if (Test-Path -LiteralPath $galleryLauncher) {
    $galleryShortcutPath = Join-Path $startupDirectory 'PhotoBackupGallery.lnk'
    $galleryShortcut = $shell.CreateShortcut($galleryShortcutPath)
    $galleryShortcut.TargetPath = $powerShell
    $galleryShortcut.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$galleryLauncher`""
    $galleryShortcut.WorkingDirectory = $projectRoot
    $galleryShortcut.WindowStyle = 7
    $galleryShortcut.Description = 'Start the MinIO photo gallery at logon'
    $galleryShortcut.Save()
    Write-Host "Installed startup shortcut: $galleryShortcutPath"
}

if (-not $NoStart) {
    & $powerShell -NoProfile -ExecutionPolicy Bypass -File $launcher
    if (Test-Path -LiteralPath $galleryLauncher) {
        & $powerShell -NoProfile -ExecutionPolicy Bypass -File $galleryLauncher
    }
}
