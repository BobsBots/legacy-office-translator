# service.ps1 - the local stand-in for Microsoft's retired Office translator.
# Started at logon by the scheduled task that install.ps1 creates. See docs/HOW-IT-WORKS.md.
#
#  127.0.0.1:443   HTTPS, for Office. Office POSTs the whole email as HTML and FREEZES until it
#                  gets an answer, so we answer at once with a tiny "Translating..." page that
#                  redirects the browser to the result port, and translate in the background.
#  127.0.0.1:8789  plain HTTP, local only: /r/<id> serves "still working" (auto-refreshing)
#                  until the translation is ready, then the translated email.
# The same email clicked twice gets the same id, so it is translated (and paid for) once.
param([int]$Minutes = 0)   # 0 = run until stopped (tests use a limit)
. (Join-Path $PSScriptRoot 'common.ps1')
$cfg = Get-LotConfig
$state = Get-LotState
if (-not $state -or -not $state.leafThumbprint) { Write-LotLog 'not installed (no state.json); run install.ps1'; exit 1 }
New-Item -ItemType Directory -Force -Path $script:JobsDir | Out-Null
if (-not (Test-Path -LiteralPath $script:CostFile)) { Set-Content -LiteralPath $script:CostFile -Value 'time,generation_id,model,prompt_tokens,completion_tokens,cost_usd' }

function Page([string]$title, [string]$msg, [int]$refresh, [string]$to) {
    $meta = if ($to) { "<meta http-equiv='refresh' content='$refresh;url=$to'>" } elseif ($refresh -gt 0) { "<meta http-equiv='refresh' content='$refresh'>" } else { '' }
    return "<!doctype html><html><head><meta charset='utf-8'>$meta<title>$title</title></head><body style='font-family:Segoe UI,Arial,sans-serif;margin:3em;color:#333'><h2>$title</h2><p>$msg</p></body></html>"
}

function Send($stream, [int]$code, [string]$html) {
    $b = [Text.Encoding]::UTF8.GetBytes($html)
    $reason = @{ 200 = 'OK'; 404 = 'Not Found' }[$code]
    $h = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $code $reason`r`nContent-Type: text/html; charset=utf-8`r`nCache-Control: no-store`r`nContent-Length: $($b.Length)`r`nConnection: close`r`n`r`n")
    $stream.Write($h, 0, $h.Length); $stream.Write($b, 0, $b.Length); $stream.Flush()
}

function Read-Request($stream) {
    $ms = New-Object IO.MemoryStream; $buf = New-Object byte[] 65536; $hdrEnd = -1; $want = -1
    while ($true) {
        try { $r = $stream.Read($buf, 0, $buf.Length) } catch { break }
        if ($r -le 0) { break }
        $ms.Write($buf, 0, $r)
        $all = $ms.ToArray()
        if ($hdrEnd -lt 0) { $hdrEnd = [Text.Encoding]::ASCII.GetString($all).IndexOf("`r`n`r`n") }
        if ($hdrEnd -ge 0 -and $want -lt 0) {
            $want = if ([Text.Encoding]::ASCII.GetString($all, 0, $hdrEnd) -match '(?im)^Content-Length:\s*(\d+)') { [int]$Matches[1] } else { 0 }
        }
        if ($hdrEnd -ge 0 -and ($all.Length - ($hdrEnd + 4)) -ge $want) { break }
    }
    $all = $ms.ToArray()
    if ($hdrEnd -lt 0) { return $null }
    return @{ Head = [Text.Encoding]::ASCII.GetString($all, 0, $hdrEnd); Body = [Text.Encoding]::UTF8.GetString($all, $hdrEnd + 4, $all.Length - ($hdrEnd + 4)) }
}

function Handle-Office($ssl) {
    $req = Read-Request $ssl
    if (-not $req) { Write-LotLog 'office: incomplete request'; return }
    Write-LotLog ("office: {0} ({1} chars)" -f ($req.Head -split "`r`n")[0], $req.Body.Length)
    if ($req.Head -match '(?im)^SOAPAction:') { Send $ssl 200 ''; return }   # "translate a word or sentence" box: not supported
    if ($req.Body.Trim().Length -eq 0) { Send $ssl 200 (Page 'Nothing to translate' '' 0 $null); return }
    $sha = [Security.Cryptography.SHA256]::Create()
    $id = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($req.Body))[0..7] | ForEach-Object { $_.ToString('x2') })
    $in = Join-Path $script:JobsDir "$id.in.html"
    if (Test-Path -LiteralPath (Join-Path $script:JobsDir "$id.out.html")) { Write-LotLog "  $id already translated, reusing" }
    elseif (Test-Path -LiteralPath $in) { Write-LotLog "  $id already running" }
    else {
        Set-Content -LiteralPath $in -Value $req.Body -Encoding utf8 -NoNewline
        Start-Process -FilePath (Join-Path $PSHOME 'pwsh.exe') -WindowStyle Hidden -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join-Path $PSScriptRoot 'translate-job.ps1')`"", '-Id', $id)
        Write-LotLog "  $id job started"
    }
    Send $ssl 200 (Page 'Translating&hellip;' 'Opening the translation in a moment.' 0 "http://127.0.0.1:$($cfg.resultPort)/r/$id")
}

function Handle-Result($stream) {
    $req = Read-Request $stream
    if (-not $req) { return }
    if (($req.Head -split "`r`n")[0] -notmatch '^GET /r/([0-9a-f]{16})\b') { Send $stream 404 (Page 'Not found' '' 0 $null); return }
    $id = $Matches[1]
    $out = Join-Path $script:JobsDir "$id.out.html"; $err = Join-Path $script:JobsDir "$id.err.txt"; $in = Join-Path $script:JobsDir "$id.in.html"
    if (Test-Path -LiteralPath $out) { Send $stream 200 (Get-Content -LiteralPath $out -Raw -Encoding utf8) }
    elseif (Test-Path -LiteralPath $err) {
        $e = [Net.WebUtility]::HtmlEncode((Get-Content -LiteralPath $err -Raw))
        Remove-Item -LiteralPath $in, $err -ErrorAction SilentlyContinue   # next click retries
        Send $stream 200 (Page 'Translation failed' "$e<br><br>Translate again in Office to retry. Log: $($script:LogFile)" 0 $null)
    }
    elseif (Test-Path -LiteralPath $in) {
        $age = [int]((Get-Date) - (Get-Item -LiteralPath $in).LastWriteTime).TotalSeconds
        Send $stream 200 (Page 'Translating&hellip;' "Working on it ($age s). This page updates by itself." 2 $null)
    }
    else { Send $stream 404 (Page 'Unknown translation' 'Translate again in Office.' 0 $null) }
}

# job files contain email text: keep them only as long as configured
Get-ChildItem -LiteralPath $script:JobsDir -File | Where-Object { $_.LastWriteTime -lt (Get-Date).AddHours(-$cfg.keepJobsHours) } | Remove-Item -ErrorAction SilentlyContinue

$cert = Get-Item ("Cert:\CurrentUser\My\{0}" -f $state.leafThumbprint)
$tls = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 443)
$web = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, [int]$cfg.resultPort)
try { $tls.Start(); $web.Start() }
catch { Write-LotLog ("cannot listen (is port 443 or {0} in use?): {1}" -f $cfg.resultPort, $_.Exception.Message); exit 1 }
Write-LotLog ("service start: model {0}, target {1}, endpoint {2}" -f $cfg.model, $cfg.targetLanguage, $cfg.endpoint)
$end = if ($Minutes -gt 0) { (Get-Date).AddMinutes($Minutes) } else { [datetime]::MaxValue }
$lastSweep = Get-Date
try {
    while ((Get-Date) -lt $end) {
        $busy = $false
        if ($tls.Pending()) {
            $busy = $true
            $c = $tls.AcceptTcpClient(); $ssl = [Net.Security.SslStream]::new($c.GetStream(), $false)
            try { $ssl.ReadTimeout = 15000; $ssl.WriteTimeout = 15000; $ssl.AuthenticateAsServer($cert, $false, [Security.Authentication.SslProtocols]'Tls12', $false); Handle-Office $ssl }
            catch { Write-LotLog ("office connection error: {0}" -f ($_.Exception.InnerException ?? $_.Exception).Message) }
            finally { $ssl.Dispose(); $c.Close() }
        }
        if ($web.Pending()) {
            $busy = $true
            $c = $web.AcceptTcpClient(); $s = $c.GetStream()
            try { $s.ReadTimeout = 5000; Handle-Result $s } catch { Write-LotLog ("result connection error: {0}" -f $_.Exception.Message) } finally { $c.Close() }
        }
        if (((Get-Date) - $lastSweep).TotalHours -ge 1) {
            Get-ChildItem -LiteralPath $script:JobsDir -File | Where-Object { $_.LastWriteTime -lt (Get-Date).AddHours(-$cfg.keepJobsHours) } | Remove-Item -ErrorAction SilentlyContinue
            $lastSweep = Get-Date
        }
        if (-not $busy) { Start-Sleep -Milliseconds 100 }
    }
}
finally { $tls.Stop(); $web.Stop(); Write-LotLog 'service stop' }
