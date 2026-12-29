#Requires -Version 5.1
<#
.SYNOPSIS
Copies a photo archive to an rclone remote and optionally verifies it.

.DESCRIPTION
Uses "rclone copy", so files deleted locally are never deleted from the remote.
Intended for a PC photo archive or an Immich UPLOAD_LOCATION folder.

.PARAMETER Source
Local folder to back up.

.PARAMETER Remote
rclone destination, for example: iphone_s3:iphone-archive

.PARAMETER Preset
Photos  - copy everything under Source.
Immich  - skip generated thumbs and transcoded videos (they can be regenerated).
Custom  - copy everything under Source.

.PARAMETER Verify
Run a fast one-way check (file existence and size) after copying.

.PARAMETER DeepVerify
Download and compare file contents after copying. Slower, more bandwidth.

.EXAMPLE
.\rclone-sync.ps1 -Source D:\Immich\immich-data -Remote iphone_s3:iphone-archive/immich -Preset Immich -Verify

.EXAMPLE
.\rclone-sync.ps1 -Source D:\iPhoneArchive -Remote iphone_s3:iphone-archive/pc -Verify -DeepVerify
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Source,

    [Parameter(Mandatory = $true)]
    [string]$Remote,

    [ValidateSet('Photos', 'Immich', 'Custom')]
    [string]$Preset = 'Photos',

    [switch]$Verify,

    [switch]$DeepVerify,

    [switch]$DryRun,

    [string]$LogDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Resolve-Rclone {
    $cmd = Get-Command -Name 'rclone.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    $cmd = Get-Command -Name 'rclone' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    $packages = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    if (Test-Path -LiteralPath $packages) {
        $candidate = Get-ChildItem -LiteralPath $packages -Filter 'rclone.exe' -Recurse -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending |
            Select-Object -First 1
        if ($candidate) { return $candidate.FullName }
    }

    throw 'rclone.exe not found. Install it with: winget install Rclone.Rclone'
}

$rclone = Resolve-Rclone

function Invoke-Rclone {
    param([string[]]$Arguments)

    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $rclone @Arguments | Out-Host
        return $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
}

if ($Remote -notmatch '^[^:]+:') {
    throw "Remote must be an rclone remote path, for example: iphone_s3:iphone-archive"
}

if (-not (Test-Path -LiteralPath $Source -PathType Container)) {
    throw "Source folder not found: $Source"
}
$Source = (Resolve-Path -LiteralPath $Source).Path

if (-not $LogDirectory) {
    $LogDirectory = Join-Path (Split-Path -Parent $PSScriptRoot) 'logs'
}
New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$logFile = Join-Path $LogDirectory ("rclone-sync-{0}.log" -f $stamp)

$filterArgs = @()
if ($Preset -eq 'Immich') {
    # Keep originals, database dumps, and profile images; generated files can be rebuilt.
    $filterArgs += @('--exclude', 'thumbs/**')
    $filterArgs += @('--exclude', 'encoded-video/**')
}

$commonArgs = @(
    '--fast-list',
    '--retries', '3',
    '--low-level-retries', '10',
    '--log-file', $logFile,
    '--log-level', 'INFO'
) + $filterArgs

$copyArgs = @(
    'copy', $Source, $Remote,
    '--transfers', '4',
    '--checkers', '8'
) + $commonArgs

if ($DryRun) {
    $copyArgs += '--dry-run'
}

Write-Host ("Copying {0} -> {1}" -f $Source, $Remote)
$copyExitCode = Invoke-Rclone -Arguments $copyArgs
if ($copyExitCode -ne 0) {
    throw ("rclone copy failed with exit code {0}. See log: {1}" -f $copyExitCode, $logFile)
}

if ($Verify -or $DeepVerify) {
    if ($DryRun) {
        Write-Host 'Dry run: skipping verification.'
    }
    else {
        $checkArgs = @(
            'check', $Source, $Remote,
            '--one-way',
            '--checkers', '8'
        ) + $commonArgs

        if ($DeepVerify) {
            $checkArgs += '--download'
            Write-Host 'Verifying file contents by downloading objects...'
        }
        else {
            $checkArgs += '--size-only'
            Write-Host 'Verifying that every source file exists remotely with the same size...'
        }

        $checkExitCode = Invoke-Rclone -Arguments $checkArgs
        if ($checkExitCode -ne 0) {
            throw ("rclone verification failed with exit code {0}. See log: {1}" -f $checkExitCode, $logFile)
        }
    }
}

# Keep the newest 30 logs from this script.
Get-ChildItem -LiteralPath $LogDirectory -Filter 'rclone-sync-*.log' -File -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending |
    Select-Object -Skip 30 |
    Remove-Item -Force -ErrorAction SilentlyContinue

Write-Host ("Done. Log: {0}" -f $logFile)
