#Requires -Version 7
# install.ps1 - Legacy Office Translator. Run in PowerShell 7 AS ADMINISTRATOR (for the hosts file),
# from the account that uses Outlook. Read docs/SECURITY.md first: this installs a certificate root.
#
#  1. Creates a root certificate that is CONSTRAINED to ONE name (ssl.translatoruser.net),
#     website-use only, cannot create sub-authorities.
#  2. Signs one website certificate for that name with it.
#  3. PROVES the constraints with Windows' own validation (a decoy certificate for another name
#     must be rejected, the real one must not be usable for code signing). Aborts if not.
#  4. DESTROYS the root's private key. Nobody, including you, can sign anything with it again.
#  5. Points ssl.translatoruser.net at 127.0.0.1 in the hosts file.
#  6. Registers a logon task that runs the service as you, starts it, and runs a self-test.
# Undo everything with uninstall.ps1.
param([switch]$SkipSelfTest)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'src\common.ps1')

function Step([string]$m) { Write-Host ''; Write-Host "== $m"; Write-LotLog "install: $m" }
function Ok([string]$m) { Write-Host "   ok  $m" }
function Fail([string]$m) { Write-Host "   FAIL $m"; Write-LotLog "install FAIL: $m"; throw $m }

if (-not (Test-LotAdmin)) { Fail 'Run this in PowerShell 7 as administrator (the hosts file needs it).' }
if (Get-LotState) { Fail 'Already installed. Run uninstall.ps1 first if you want to reinstall.' }

Step 'Pre-flight'
$busy = Get-NetTCPConnection -LocalPort 443 -State Listen -ErrorAction SilentlyContinue | Where-Object { $_.LocalAddress -in '127.0.0.1', '0.0.0.0', '::' }
if ($busy) { Fail ("Port 443 is already in use by process {0}. The service needs it." -f (($busy | ForEach-Object { (Get-Process -Id $_.OwningProcess).ProcessName }) -join ', ')) }
Ok 'port 443 is free'
$prov = Get-ChildItem 'HKCU:\Software\Microsoft\Office\*\Common\Research\Sources' -ErrorAction SilentlyContinue | Get-ChildItem | Where-Object { (Get-ItemProperty $_.PSPath).QueryPath -match 'translatoruser' }
if ($prov) { Ok ("Office translator provider found: {0}" -f (Get-ItemProperty $prov[0].PSPath).QueryPath) }
else { Write-Host '   warn no Office translator provider found in the registry; open the Research pane''s Translation once, then re-check with doctor.ps1' }
New-Item -ItemType Directory -Force -Path $script:DataDir, $script:JobsDir | Out-Null
$localCfg = Join-Path $script:DataDir 'config.json'
if (-not (Test-Path $localCfg)) { Copy-Item (Join-Path $PSScriptRoot 'config.example.json') $localCfg; Ok "config written to $localCfg" }
$cfg = Get-LotConfig
if (Test-Path -LiteralPath $cfg.apiKeyFile) { Ok "API key file found ($($cfg.apiKeyFile))" } else { Write-Host "   warn no API key file at $($cfg.apiKeyFile); translation will fail until you create it (see README)" }

Step 'Certificate: constrained root + website certificate'
$my = 'Cert:\CurrentUser\My'
$root = New-SelfSignedCertificate -CertStoreLocation $my -Subject "CN=Legacy Office Translator root (only valid for $script:TranslatorHost)" `
    -KeyUsage CertSign, CRLSign -KeyExportPolicy NonExportable -NotAfter (Get-Date).AddYears(10) `
    -TextExtension @('2.5.29.19={critical}{text}ca=1&pathlength=0',
                     "2.5.29.30={critical}{text}subtree=include&DNS=$script:TranslatorHost",
                     '2.5.29.37={text}1.3.6.1.5.5.7.3.1')
$leaf = New-SelfSignedCertificate -CertStoreLocation $my -Signer $root -DnsName $script:TranslatorHost `
    -KeyExportPolicy NonExportable -NotAfter (Get-Date).AddYears(10) -TextExtension @('2.5.29.37={text}1.3.6.1.5.5.7.3.1')
$decoy = New-SelfSignedCertificate -CertStoreLocation $my -Signer $root -DnsName 'decoy.example.com' `
    -NotAfter (Get-Date).AddDays(1) -TextExtension @('2.5.29.37={text}1.3.6.1.5.5.7.3.1')
Ok "root $($root.Thumbprint), certificate $($leaf.Thumbprint)"

Step 'Trust the root (Windows will ask you to confirm: click Yes)'
$pub = Join-Path $script:DataDir 'root-public.cer'
Export-Certificate -Cert $root -FilePath $pub -Type CERT | Out-Null
Import-Certificate -FilePath $pub -CertStoreLocation 'Cert:\CurrentUser\Root' | Out-Null
if (-not (Test-Path "Cert:\CurrentUser\Root\$($root.Thumbprint)")) {
    Remove-Item "$my\$($root.Thumbprint)", "$my\$($leaf.Thumbprint)", "$my\$($decoy.Thumbprint)" -DeleteKey -ErrorAction SilentlyContinue
    Fail 'The root was not trusted (did you click No?). Nothing was left installed.'
}
Ok 'trusted for this Windows user only (CurrentUser\Root)'

Step 'PROVE the constraints with Windows'' own validation'
function Test-Chain($cert, [string]$eku) {
    $ch = [Security.Cryptography.X509Certificates.X509Chain]::new()
    $ch.ChainPolicy.RevocationMode = 'NoCheck'
    [void]$ch.ChainPolicy.ApplicationPolicy.Add([Security.Cryptography.Oid]::new($eku))
    $ok = $ch.Build($cert)
    $script:LastChainStatus = ($ch.ChainStatus | ForEach-Object { $_.Status }) -join ','
    return [bool]$ok
}
$a = Test-Chain $leaf '1.3.6.1.5.5.7.3.1';  $sa = $script:LastChainStatus
$b = Test-Chain $decoy '1.3.6.1.5.5.7.3.1'; $sb = $script:LastChainStatus
$c = Test-Chain $leaf '1.3.6.1.5.5.7.3.3';  $sc = $script:LastChainStatus
Write-Host ("   real certificate as website      : valid={0} [{1}]  (must be True)" -f $a, $sa)
Write-Host ("   decoy.example.com as website     : valid={0} [{1}]  (must be False)" -f $b, $sb)
Write-Host ("   real certificate for code signing: valid={0} [{1}]  (must be False)" -f $c, $sc)
Write-LotLog ("install proof: real={0} [{1}] decoy={2} [{3}] codesign={4} [{5}]" -f $a, $sa, $b, $sb, $c, $sc)
$proved = $a -and -not $b -and -not $c

Step 'Destroy the root private key and the decoy'
Remove-Item -LiteralPath "$my\$($decoy.Thumbprint)" -DeleteKey
Remove-Item -LiteralPath "$my\$($root.Thumbprint)" -DeleteKey
$keyGone = -not (Test-Path "$my\$($root.Thumbprint)") -and -not (Get-Item "Cert:\CurrentUser\Root\$($root.Thumbprint)").HasPrivateKey
if (-not $keyGone) { Fail 'The root private key could not be confirmed destroyed.' }
Ok 'root private key destroyed; only its public half remains, as the trust anchor'
if (-not $proved) {
    Remove-Item "$my\$($leaf.Thumbprint)" -DeleteKey -ErrorAction SilentlyContinue
    Write-Host '   removing the root again: Windows will ask you to confirm, click Yes'
    [void](Remove-LotRootCert $root.Thumbprint)
    Fail 'Constraints NOT proved on this Windows; certificates removed, nothing installed.'
}
Ok 'constraints proved and key destroyed'

Step 'Hosts file'
$hosts = "$env:SystemRoot\System32\drivers\etc\hosts"
Copy-Item -LiteralPath $hosts -Destination (Join-Path $script:DataDir 'hosts.before-install') -Force
$lines = @(Get-Content -LiteralPath $hosts | Where-Object { $_ -notmatch [regex]::Escape($script:TranslatorHost) })
$lines += "127.0.0.1 $script:TranslatorHost  # legacy-office-translator"
Set-Content -LiteralPath $hosts -Value $lines -Encoding ascii
ipconfig /flushdns | Out-Null
$resolved = (Resolve-DnsName $script:TranslatorHost -Type A -ErrorAction SilentlyContinue | Where-Object Type -eq A).IPAddress
if ($resolved -contains '127.0.0.1') { Ok "$script:TranslatorHost -> 127.0.0.1" } else { Fail "hosts entry did not take effect (resolves to $resolved)" }

[pscustomobject]@{ installedAt = (Get-Date).ToString('s'); user = "$env:USERDOMAIN\$env:USERNAME"; rootThumbprint = $root.Thumbprint; leafThumbprint = $leaf.Thumbprint; repo = $PSScriptRoot } |
    ConvertTo-Json | Set-Content -LiteralPath $script:StateFile -Encoding utf8

Step 'Start at logon (scheduled task, runs as you)'
$act = New-ScheduledTaskAction -Execute (Join-Path $PSHOME 'pwsh.exe') -Argument ("-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"{0}`"" -f (Join-Path $PSScriptRoot 'src\service.ps1'))
$trg = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
$set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
$prn = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
Register-ScheduledTask -TaskName $script:TaskName -TaskPath '\' -Action $act -Trigger $trg -Settings $set -Principal $prn -Description 'Local stand-in for Office 2016''s retired translator. See the repository README.' -Force | Out-Null
Start-ScheduledTask -TaskName $script:TaskName
$deadline = (Get-Date).AddSeconds(20)
do { Start-Sleep -Seconds 1 } until ((Get-NetTCPConnection -LocalPort 443 -State Listen -ErrorAction SilentlyContinue) -or (Get-Date) -gt $deadline)
if (Get-NetTCPConnection -LocalPort 443 -State Listen -ErrorAction SilentlyContinue) { Ok 'service running' } else { Fail "service did not start; see $($script:LogFile)" }

if (-not $SkipSelfTest) {
    Step 'Self-test'
    & (Join-Path $PSScriptRoot 'doctor.ps1') -Translate
}
Write-Host ''
Write-Host 'Done. In Office: Research pane > Translation > DOUBLE-click "Translate the whole document".'
