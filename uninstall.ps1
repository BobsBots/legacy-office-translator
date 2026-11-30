#Requires -Version 7
# uninstall.ps1 - removes everything install.ps1 added. Run in PowerShell 7 AS ADMINISTRATOR.
#   -KeepData  keep %LOCALAPPDATA%\LegacyOfficeTranslator (config, log, cost history)
param([switch]$KeepData)
. (Join-Path $PSScriptRoot 'src\common.ps1')
if (-not (Test-LotAdmin)) { Write-Host 'Run this in PowerShell 7 as administrator.'; exit 1 }
$state = Get-LotState

Write-Host '== Scheduled task and service'
if (Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $script:TaskName -Confirm:$false
    Write-Host '   removed task'
}
Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" | Where-Object { $_.CommandLine -match 'legacy-office-translator|LegacyOfficeTranslator' -and $_.CommandLine -match 'service\.ps1|translate-job\.ps1' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force; Write-Host "   stopped process $($_.ProcessId)" }

Write-Host '== Certificates'
if ($state) {
    $p = "Cert:\CurrentUser\My\$($state.leafThumbprint)"
    if (Test-Path $p) { Remove-Item -LiteralPath $p -DeleteKey; Write-Host '   removed website certificate' }
    if (Test-Path "Cert:\CurrentUser\Root\$($state.rootThumbprint)") {
        Write-Host '   removing the root: Windows will ask you to confirm, click Yes'
        if (Remove-LotRootCert $state.rootThumbprint) { Write-Host '   removed root' } else { Write-Host '   ROOT NOT REMOVED (did you click No?). Remove "Legacy Office Translator root" in certmgr.msc > Trusted Root Certification Authorities.' }
    }
}
else { Write-Host '   no state.json: certificates not removed automatically (look for "Legacy Office Translator root" in certmgr.msc)' }

Write-Host '== Hosts file'
$hosts = "$env:SystemRoot\System32\drivers\etc\hosts"
$before = @(Get-Content -LiteralPath $hosts)
$after = @($before | Where-Object { $_ -notmatch 'legacy-office-translator' })
if ($after.Count -ne $before.Count) { Set-Content -LiteralPath $hosts -Value $after -Encoding ascii; ipconfig /flushdns | Out-Null; Write-Host '   removed hosts entry' } else { Write-Host '   no entry found' }

if (-not $KeepData -and (Test-Path $script:DataDir)) { Remove-Item -LiteralPath $script:DataDir -Recurse -Force; Write-Host "== Removed $($script:DataDir)" }
elseif ($KeepData -and (Test-Path $script:StateFile)) { Remove-Item -LiteralPath $script:StateFile; Write-Host '== Kept data folder (state.json removed)' }
Write-Host 'Uninstalled. Office translation is back to Microsoft''s (dead) service.'
