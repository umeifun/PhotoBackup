#Requires -Version 5.1
<#
.SYNOPSIS
Copies an S3/rclone archive down to a local PC folder.

.DESCRIPTION
Uses "rclone copy", so local files that are no longer in the remote are kept.
This is intended to make a second local copy of a phone-to-S3 backup.

.PARAMETER Remote
rclone source, for example: iphone_s3:iphone-archive

.PARAMETER Destination
Local destination folder. Created if it does not exist.

.EXAMPLE
.\pull-from-s3.ps1 -Remote iphone_s3:iphone-archive -Destination D:\iPhoneArchive -Verify

.EXAMPLE
.\pull-from-s3.ps1 -Remote iphone_s3:iphone-archive -Destination D:\iPhoneArchive -Verify -DeepVerify
#>
[CmdletBinding()]
param(
    [string]$Remote = 'iphone_s3:iphone-archive',

    [string]$Destination = 'D:\iPhoneArchive',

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
    throw 'Remote must be an rclone remote path, for example: iphone_s3:iphone-archive'
}

New-Item -ItemType Directory -Path $Destination -Force | Out-Null
$Destination = (Resolve-Path -LiteralPath $Destination).Path

if (-not $LogDirectory) {
    $LogDirectory = Join-Path (Split-Path -Parent $PSScriptRoot) 'logs'
}
New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$logFile = Join-Path $LogDirectory ("rclone-pull-{0}.log" -f $stamp)

$commonArgs = @(
    '--fast-list',
    '--retries', '3',
    '--low-level-retries', '10',
    '--log-file', $logFile,
    '--log-level', 'INFO'
)

$copyArgs = @(
    'copy', $Remote, $Destination,
    '--transfers', '4',
    '--checkers', '8'
) + $commonArgs

if ($DryRun) {
    $copyArgs += '--dry-run'
}

Write-Host ("Pulling {0} -> {1}" -f $Remote, $Destination)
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
            'check', $Remote, $Destination,
            '--one-way',
            '--checkers', '8'
        ) + $commonArgs

        if ($DeepVerify) {
            $checkArgs += '--download'
            Write-Host 'Verifying file contents by downloading objects...'
        }
        else {
            $checkArgs += '--size-only'
            Write-Host 'Verifying that every remote file exists locally with the same size...'
        }

        $checkExitCode = Invoke-Rclone -Arguments $checkArgs
        if ($checkExitCode -ne 0) {
            throw ("rclone verification failed with exit code {0}. See log: {1}" -f $checkExitCode, $logFile)
        }
    }
}

Get-ChildItem -LiteralPath $LogDirectory -Filter 'rclone-pull-*.log' -File -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending |
    Select-Object -Skip 30 |
    Remove-Item -Force -ErrorAction SilentlyContinue

Write-Host ("Done. Log: {0}" -f $logFile)
