# common.ps1 - shared paths and helpers. Dot-sourced by every script.
# Nothing machine- or person-specific lives in the repository: all state is under
# %LOCALAPPDATA%\LegacyOfficeTranslator.

$script:AppName   = 'Legacy Office Translator'
$script:RepoRoot  = Split-Path $PSScriptRoot -Parent
$script:DataDir   = Join-Path $env:LOCALAPPDATA 'LegacyOfficeTranslator'
$script:JobsDir   = Join-Path $script:DataDir 'jobs'
$script:LogFile   = Join-Path $script:DataDir 'service.log'
$script:CostFile  = Join-Path $script:DataDir 'costs.csv'
$script:StateFile = Join-Path $script:DataDir 'state.json'
$script:TranslatorHost = 'ssl.translatoruser.net'   # Microsoft's retired Office translator address ($Host is reserved in PowerShell)
$script:TaskName  = 'Legacy Office Translator'

function Get-LotConfig {
    $local = Join-Path $script:DataDir 'config.json'
    $file = if (Test-Path -LiteralPath $local) { $local } else { Join-Path $script:RepoRoot 'config.example.json' }
    $c = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
    $c.apiKeyFile = [Environment]::ExpandEnvironmentVariables($c.apiKeyFile)
    return $c
}

function Get-LotState {
    if (Test-Path -LiteralPath $script:StateFile) { return Get-Content -LiteralPath $script:StateFile -Raw | ConvertFrom-Json }
    return $null
}

function Write-LotLog([string]$m) {
    New-Item -ItemType Directory -Force -Path $script:DataDir | Out-Null
    Add-Content -LiteralPath $script:LogFile -Value ('{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $m)
}

function Remove-LotRootCert([string]$thumbprint) {
    # Removing from CurrentUser\Root needs Windows' confirmation dialog. PowerShell's Cert: drive
    # refuses ("UI is not allowed"), so use the X509Store API, which shows the dialog.
    $s = [Security.Cryptography.X509Certificates.X509Store]::new('Root', 'CurrentUser')
    $s.Open('ReadWrite')
    try {
        $c = $s.Certificates | Where-Object Thumbprint -eq $thumbprint
        if ($c) { $s.Remove($c) }
    } finally { $s.Close() }
    return -not (Test-Path "Cert:\CurrentUser\Root\$thumbprint")
}

function Test-LotAdmin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
