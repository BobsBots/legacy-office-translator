#Requires -Version 7
# doctor.ps1 - checks every piece of the setup and says exactly which one is broken.
#   -Translate  also send a short sample through the whole path (one small paid call on OpenRouter)
param([switch]$Translate)
. (Join-Path $PSScriptRoot 'src\common.ps1')
$bad = 0
function Check([string]$name, [bool]$ok, [string]$detail) {
    $mark = if ($ok) { 'ok  ' } else { 'FAIL'; $script:bad++ }
    Write-Host ("   {0} {1}{2}" -f $mark, $name, $(if ($detail) { " - $detail" } else { '' }))
}

$state = Get-LotState
$cfg = Get-LotConfig
Check 'installed (state.json)' ([bool]$state) $(if ($state) { "since $($state.installedAt)" } else { 'run install.ps1' })
if ($state) {
    Check 'root certificate trusted' (Test-Path "Cert:\CurrentUser\Root\$($state.rootThumbprint)") ''
    $leaf = Get-Item "Cert:\CurrentUser\My\$($state.leafThumbprint)" -ErrorAction SilentlyContinue
    Check 'website certificate present with its key' ([bool]$leaf -and $leaf.HasPrivateKey) ''
    if ($leaf) {
        $ch = [Security.Cryptography.X509Certificates.X509Chain]::new(); $ch.ChainPolicy.RevocationMode = 'NoCheck'
        $ok = $ch.Build($leaf)
        Check 'certificate validates for websites' $ok (($ch.ChainStatus | ForEach-Object { $_.Status }) -join ',')
    }
    Check 'root private key is gone' (-not (Test-Path "Cert:\CurrentUser\My\$($state.rootThumbprint)")) ''
}
$ip = (Resolve-DnsName $script:TranslatorHost -Type A -ErrorAction SilentlyContinue | Where-Object Type -eq A).IPAddress
Check "hosts: $script:TranslatorHost -> 127.0.0.1" ($ip -contains '127.0.0.1') "resolves to $ip"
$task = Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
Check 'logon task registered' ([bool]$task) $(if ($task) { "state $($task.State)" } else { '' })
Check 'service listening on 127.0.0.1:443' ([bool](Get-NetTCPConnection -LocalPort 443 -State Listen -ErrorAction SilentlyContinue)) ''
Check "result pages on 127.0.0.1:$($cfg.resultPort)" ([bool](Get-NetTCPConnection -LocalPort $cfg.resultPort -State Listen -ErrorAction SilentlyContinue)) ''
$prov = Get-ChildItem 'HKCU:\Software\Microsoft\Office\*\Common\Research\Sources' -ErrorAction SilentlyContinue | Get-ChildItem | ForEach-Object { Get-ItemProperty $_.PSPath } | Where-Object { $_.ProviderName -match 'Translator' -and $_.QueryPath }
$qp = ($prov | Select-Object -First 1).QueryPath
Check 'Office translator provider points at the retired address' ($qp -match [regex]::Escape("https://$script:TranslatorHost/")) $(if ($qp) { $qp } else { 'not found in registry' })
$isOR = $cfg.endpoint -match 'openrouter\.ai'
Check 'API key file' ((Test-Path -LiteralPath $cfg.apiKeyFile) -or -not $isOR) $cfg.apiKeyFile
Write-Host ("   info model {0}, target {1}, endpoint {2}" -f $cfg.model, $cfg.targetLanguage, $cfg.endpoint)
if (Test-Path $script:CostFile) {
    $today = (Get-Date).ToString('yyyy-MM-dd')
    $spent = (Import-Csv $script:CostFile | Where-Object { $_.time.StartsWith($today) -and $_.generation_id -ne 'PENDING' -and $_.cost_usd } | Measure-Object -Property cost_usd -Sum).Sum
    Write-Host ("   info spent today `${0:N4} of the `${1:N2} daily cap" -f [double]$spent, $cfg.dailySpendCapUsd)
}

if ($Translate -and $bad -eq 0) {
    Write-Host '   ...  test translation through the same HTTPS path Office uses'
    $sample = Join-Path $PSScriptRoot 'samples\sample-nl.html'
    $curl = "$env:SystemRoot\System32\curl.exe"
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $first = (& $curl -sS --ssl-revoke-best-effort -H 'Content-Type: application/x-www-form-urlencoded' --data-binary "@$sample" "https://$script:TranslatorHost/officetrans/httpquery.aspx" 2>&1) -join ''
    $replyMs = $sw.ElapsedMilliseconds
    $url = [regex]::Match($first, "url=(http://127\.0\.0\.1:\d+/r/[0-9a-f]+)").Groups[1].Value
    Check 'instant reply to Office (TLS, certificate checked)' ([bool]$url) ("{0} ms" -f $replyMs)
    if ($url) {
        do { Start-Sleep -Seconds 2; $page = (& $curl -s $url) -join "`n" } until ($page -notmatch 'Working on it' -or $sw.Elapsed.TotalSeconds -gt 90)
        $failed = $page -match 'Translation failed'
        $text = ($page -replace '(?is)<head.*?</head>', '' -replace '<[^>]+>', ' ' -replace '\s+', ' ').Trim()
        Check 'translated page' (-not $failed -and $page -notmatch 'Working on it') ("after {0:N0} s: {1}" -f $sw.Elapsed.TotalSeconds, $text.Substring(0, [Math]::Min(160, $text.Length)))
    }
}
Write-Host ''
if ($bad) { Write-Host "$bad problem(s). Log: $($script:LogFile)" } else { Write-Host 'All checks passed.' }
exit $bad
