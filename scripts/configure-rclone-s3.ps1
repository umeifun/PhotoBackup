#Requires -Version 5.1
<#
.SYNOPSIS
Creates or updates an rclone S3 remote.

.DESCRIPTION
Supports Cloudflare R2, Amazon S3, and other S3-compatible providers.
The secret key is stored in rclone's configuration file, so protect your
Windows account and do not commit the rclone config file to a repository.

.EXAMPLE
.\configure-rclone-s3.ps1 -Provider Cloudflare -Bucket iphone-archive

.EXAMPLE
.\configure-rclone-s3.ps1 -RemoteName my_s3 -Provider AWS -Region ap-southeast-1 -Bucket my-photo-bucket
#>
[CmdletBinding()]
param(
    [ValidatePattern('^[A-Za-z0-9_][A-Za-z0-9_-]*$')]
    [string]$RemoteName = 'iphone_s3',

    [ValidateSet('Cloudflare', 'AWS', 'Other')]
    [string]$Provider = 'Cloudflare',

    [string]$Endpoint,

    [string]$Region,

    [string]$AccessKeyId,

    [string]$SecretAccessKey,

    [string]$Bucket,

    [switch]$Force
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

function Invoke-RcloneQuiet {
    param([string[]]$Arguments)

    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $rclone @Arguments 2>$null | Out-Null
        return $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
}

function Get-RcloneRemoteNames {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $jsonText = (& $rclone config dump 2>$null) -join "`n"
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($jsonText)) {
            return @()
        }
        $config = $jsonText | ConvertFrom-Json
        return @($config.PSObject.Properties | ForEach-Object { $_.Name })
    }
    finally {
        $ErrorActionPreference = $previous
    }
}

$remoteExists = @(Get-RcloneRemoteNames) -contains $RemoteName

if ($remoteExists -and -not $Force) {
    throw "Remote '$RemoteName' already exists. Re-run with -Force to update it."
}

if ([string]::IsNullOrWhiteSpace($AccessKeyId)) {
    $AccessKeyId = Read-Host 'Access Key ID'
}
if ([string]::IsNullOrWhiteSpace($AccessKeyId)) {
    throw 'Access Key ID is required.'
}

if ([string]::IsNullOrWhiteSpace($SecretAccessKey)) {
    $secureSecret = Read-Host 'Secret Access Key' -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secureSecret)
    try {
        $SecretAccessKey = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    }
    finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}
if ([string]::IsNullOrWhiteSpace($SecretAccessKey)) {
    throw 'Secret Access Key is required.'
}

$rcloneProvider = $Provider
$options = @(
    'provider', $rcloneProvider,
    'access_key_id', $AccessKeyId,
    'secret_access_key', $SecretAccessKey,
    'env_auth', 'false'
)

if ($Provider -eq 'Cloudflare') {
    if ([string]::IsNullOrWhiteSpace($Endpoint)) {
        $Endpoint = Read-Host 'R2 S3 endpoint (https://<account-id>.r2.cloudflarestorage.com)'
    }
    if ($Endpoint -notmatch '^https://') {
        throw 'The R2 endpoint must start with https://'
    }
    # R2 ignores the region but rclone requires a non-empty value for this provider.
    $Region = 'auto'
}
elseif ($Provider -eq 'AWS') {
    if ([string]::IsNullOrWhiteSpace($Region)) {
        $Region = Read-Host 'AWS region (for example ap-southeast-1)'
    }
    if ([string]::IsNullOrWhiteSpace($Region)) {
        throw 'A region is required for AWS.'
    }
}
else {
    if ([string]::IsNullOrWhiteSpace($Endpoint)) {
        $Endpoint = Read-Host 'S3 endpoint URL (https://...)'
    }
    if ([string]::IsNullOrWhiteSpace($Region)) {
        $Region = Read-Host 'Region (enter auto if unsure)'
    }
    if ([string]::IsNullOrWhiteSpace($Region)) {
        throw 'A region is required.'
    }
}

$options += @('region', $Region)
if (-not [string]::IsNullOrWhiteSpace($Endpoint)) {
    $options += @('endpoint', $Endpoint)
}

if ($remoteExists) {
    $configArgs = @('config', 'update', $RemoteName) + $options + @('--non-interactive', '--obscure', '--no-output')
}
else {
    $configArgs = @('config', 'create', $RemoteName, 's3') + $options + @('--non-interactive', '--obscure', '--no-output')
}

$configExitCode = Invoke-Rclone -Arguments $configArgs
if ($configExitCode -ne 0) {
    throw ("rclone config failed with exit code {0}" -f $configExitCode)
}

$testPath = "${RemoteName}:"
if (-not [string]::IsNullOrWhiteSpace($Bucket)) {
    $testPath = "${RemoteName}:${Bucket}"
}

$testExitCode = Invoke-RcloneQuiet -Arguments @('lsd', $testPath, '--max-depth', '1', '--retries', '1')
if ($testExitCode -ne 0) {
    Write-Warning ("Remote '{0}' was saved, but the connection test failed. Check the endpoint, keys, bucket name, and token permissions. Test with: rclone lsd {1}" -f $RemoteName, $testPath)
}
else {
    Write-Host ("Remote '{0}' is configured and the connection test succeeded." -f $RemoteName)
}

Write-Host 'Credentials are stored in rclone''s config file under your Windows profile. Keep that file private.'
