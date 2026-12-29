# translator-core.ps1 - HTML-preserving translation. Dot-sourced by translate-job.ps1.
# Only the human-readable pieces go to the model: text between tags, alt="" / title=""
# values, and the <title>. The markup is never sent and never changed.
# Expects: $Config (from Get-LotConfig), Write-LotLog, $script:CostFile.

# Why pieces and not the whole HTML: Office sends the email WITH its full styling (30+ KB).
# Having a model rewrite all of it took ~60 s, and Outlook gives up well before that.
$script:SkipBlock = '(?is)<!--.*?-->|<head\b.*?</head>|<style\b.*?</style>|<script\b.*?</script>|<[^>]+>'

function Split-HtmlParts([string]$html) {
    $parts = New-Object System.Collections.Generic.List[object]
    $pos = 0
    foreach ($m in [regex]::Matches($html, $script:SkipBlock)) {
        if ($m.Index -gt $pos) { $parts.Add(@{ Text = $html.Substring($pos, $m.Index - $pos); IsText = $true }) }
        $parts.Add(@{ Text = $m.Value; IsText = $false })
        $pos = $m.Index + $m.Length
    }
    if ($pos -lt $html.Length) { $parts.Add(@{ Text = $html.Substring($pos); IsText = $true }) }
    return $parts
}

function Get-SpendToday {
    if (-not (Test-Path -LiteralPath $script:CostFile)) { return 0.0 }
    $today = (Get-Date).ToString('yyyy-MM-dd')
    $sum = 0.0
    foreach ($row in Import-Csv -LiteralPath $script:CostFile) {
        if ($row.time.StartsWith($today) -and $row.generation_id -ne 'PENDING' -and $row.cost_usd) { $sum += [double]$row.cost_usd }
    }
    return $sum
}

# Long emails are cut into batches that run side by side. One 61,000-character email sent as a
# single request took 137 s; the model writes at a fixed speed, so only parallel requests help.
$script:BatchChars = 3000

function Split-LongText([string]$s, [int]$max) {
    # Cuts at whitespace where possible and never inside an HTML entity. Joining the result gives $s back.
    $out = New-Object System.Collections.Generic.List[string]
    while ($s.Length -gt $max) {
        $cut = $s.LastIndexOfAny([char[]]" `t`r`n", $max - 1, [int]($max / 2))
        if ($cut -le 0) {
            $cut = $max
            $amp = $s.LastIndexOf('&', $max - 1, 12)
            if ($amp -gt 0 -and $s.IndexOf(';', $amp) -ge $max) { $cut = $amp }
        }
        $out.Add($s.Substring(0, $cut)); $s = $s.Substring($cut)
    }
    $out.Add($s)
    return , $out.ToArray()
}

function New-TranslateBody([string[]]$texts) {
    $cfg = $script:Config
    # A NUMBERED object, not an array: with an array the model once merged two neighbouring
    # fragments (24 back for 25 sent) and positions could no longer be trusted.
    $obj = [ordered]@{}; for ($i = 0; $i -lt $texts.Count; $i++) { $obj["$i"] = $texts[$i] }
    $sys = "Translate every value of the JSON object into $($cfg.targetLanguage). The values are consecutive fragments of one email, split where HTML tags were, so a sentence may continue into the next key: translate in context, but NEVER merge or split keys: return exactly the same keys, each with the translation of its own fragment only (a fragment may translate to a partial sentence). Leave HTML entities (like &nbsp; &amp; &#13;&#10;) as they are. Leave names, addresses, URLs, numbers and dates' digits unchanged. If a fragment is already in $($cfg.targetLanguage), return it unchanged. Return ONLY the JSON object."
    $req = @{
        model           = $cfg.model
        messages        = @(@{ role = 'system'; content = $sys }, @{ role = 'user'; content = (ConvertTo-Json -InputObject $obj -Compress) })
        response_format = @{ type = 'json_object' }
    }
    if ($cfg.endpoint -match 'openrouter\.ai') { $req.usage = @{ include = $true } }
    return ($req | ConvertTo-Json -Depth 6)
}

function Read-TranslateReply([string]$raw) {
    # Records the cost FIRST: a reply that turns out to be unusable was still billed.
    $r = $raw | ConvertFrom-Json
    if ($r.error) { throw "The translation provider reported an error: $($r.error.message)" }
    $u = $r.usage
    $cost = if ($null -ne $u.cost) { $u.cost } else { '' }
    Add-Content -LiteralPath $script:CostFile -Value ('{0:yyyy-MM-dd HH:mm:ss},{1},{2},{3},{4},{5}' -f (Get-Date), $r.id, $r.model, $u.prompt_tokens, $u.completion_tokens, $cost)
    Write-LotLog ("  model call: id {0}, model {1}, tokens {2}/{3}, cost {4}" -f $r.id, $r.model, $u.prompt_tokens, $u.completion_tokens, $cost)
    $txt = [string]$r.choices[0].message.content
    $txt = $txt -replace '^\s*```(?:json)?\s*', '' -replace '\s*```\s*$', ''
    $res = ConvertFrom-Json -InputObject $txt -AsHashtable
    if ($res -isnot [System.Collections.IDictionary]) { throw 'The model did not return a JSON object.' }
    return $res
}

function Invoke-TranslateModel([string[]]$items) {
    $cfg = $script:Config
    $isOpenRouter = $cfg.endpoint -match 'openrouter\.ai'
    # A local model handles one request at a time and may be slow; OpenRouter handles many.
    $parallel = if ($isOpenRouter) { 8 } else { 1 }
    $timeoutSec = if ($isOpenRouter) { 45 } else { 600 }
    if ($script:TestParallel) { $parallel = $script:TestParallel }
    if ($script:TestTimeoutSec) { $timeoutSec = $script:TestTimeoutSec }

    $key = ''
    if (Test-Path -LiteralPath $cfg.apiKeyFile) { $key = (Get-Content -LiteralPath $cfg.apiKeyFile -Raw).Trim() }
    elseif ($isOpenRouter) { throw "No API key file at $($cfg.apiKeyFile)" }

    # Segments: each item, cut up if long. Surrounding whitespace is kept here, not sent.
    $segs = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $items.Count; $i++) {
        foreach ($p in (Split-LongText $items[$i] $script:BatchChars)) {
            $core = $p.Trim(); $at = if ($core) { $p.IndexOf($core, [StringComparison]::Ordinal) } else { $p.Length }
            $segs.Add(@{ Item = $i; Lead = $p.Substring(0, $at); Core = $core; Trail = $p.Substring($at + $core.Length); Result = $core })
        }
    }
    $queue = New-Object System.Collections.Generic.Queue[object]
    $cur = New-Object System.Collections.Generic.List[object]; $len = 0
    foreach ($s in $segs) {
        if ($s.Core -notmatch '\p{L}') { continue }
        if ($cur.Count -and ($len + $s.Core.Length) -gt $script:BatchChars) { $queue.Enqueue(@{ Segs = $cur.ToArray(); Try = 1 }); $cur.Clear(); $len = 0 }
        $cur.Add($s); $len += $s.Core.Length
    }
    if ($cur.Count) { $queue.Enqueue(@{ Segs = $cur.ToArray(); Try = 1 }) }

    # HttpClient.Timeout covers the WHOLE reply. Invoke-RestMethod -TimeoutSec does not: in
    # PowerShell 7.4+ it only limits the wait for the reply to START, so a stalled reply hung forever.
    $http = [Net.Http.HttpClient]::new(); $http.Timeout = [TimeSpan]::FromSeconds($timeoutSec)
    if ($key) { $http.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $key) }
    # OpenRouter groups spending by the address, so it is needed besides the name. It is made up on purpose.
    $http.DefaultRequestHeaders.Add('HTTP-Referer', 'https://outlook-translator.local')
    $http.DefaultRequestHeaders.Add('X-OpenRouter-Title', 'outlook-translator')
    $running = New-Object System.Collections.Generic.List[object]; $fatal = $null; $missing = 0
    try {
        while ($running.Count -or ($queue.Count -and -not $fatal)) {
            while (-not $fatal -and $queue.Count -and $running.Count -lt $parallel) {
                if ($isOpenRouter -and $cfg.dailySpendCapUsd -gt 0) {
                    $spent = Get-SpendToday
                    if ($spent -ge $cfg.dailySpendCapUsd) { $fatal = "Daily spending cap reached: `${0:N4} of `${1:N2} today. Raise dailySpendCapUsd in config.json to continue." -f $spent, $cfg.dailySpendCapUsd; break }
                }
                $b = $queue.Dequeue()
                $content = [Net.Http.StringContent]::new((New-TranslateBody @($b.Segs | ForEach-Object { $_.Core })), [Text.Encoding]::UTF8, 'application/json')
                # A PENDING row BEFORE the call: a call that is killed mid-flight is still billed but never
                # returns its cost. A PENDING row without a matching cost row = check the provider's meter.
                Add-Content -LiteralPath $script:CostFile -Value ('{0:yyyy-MM-dd HH:mm:ss},PENDING,{1},{2} pieces,,' -f (Get-Date), $cfg.model, $b.Segs.Count)
                $b.Task = $http.PostAsync($cfg.endpoint, $content)
                $running.Add($b)
            }
            if (-not $running.Count) { break }
            [void][Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]@($running | ForEach-Object { $_.Task }))
            foreach ($b in @($running | Where-Object { $_.Task.IsCompleted })) {
                [void]$running.Remove($b)
                $why = $null; $retry = $true
                if ($b.Task.IsCanceled) { $why = "No complete answer from the translation provider within $timeoutSec seconds." }
                elseif ($b.Task.IsFaulted) { $why = $b.Task.Exception.GetBaseException().Message }
                else {
                    $resp = $b.Task.Result; $code = [int]$resp.StatusCode
                    if (-not $resp.IsSuccessStatusCode) {
                        $why = "The translation provider answered $code ($($resp.ReasonPhrase))."
                        $retry = ($code -eq 429 -or $code -ge 500)
                    }
                    else {
                        try {
                            $res = Read-TranslateReply $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                            # A key the model dropped keeps the ORIGINAL text, instead of failing the whole email.
                            for ($i = 0; $i -lt $b.Segs.Count; $i++) {
                                if ($res.Contains("$i") -and "$($res["$i"])".Length -gt 0) { $b.Segs[$i].Result = ([string]$res["$i"]).Trim() } else { $missing++ }
                            }
                        }
                        catch { $why = $_.Exception.Message }
                    }
                }
                if ($why) {
                    if ($retry -and $b.Try -lt 2 -and -not $fatal) { Write-LotLog "  batch failed, trying once more: $why"; $b.Try++; $queue.Enqueue($b) }
                    elseif (-not $fatal) { $fatal = $why }
                }
            }
        }
    }
    finally { $http.Dispose() }
    if ($fatal) { throw $fatal }
    if ($missing) { Write-LotLog ("  model dropped {0} of {1} pieces; those stay untranslated" -f $missing, $segs.Count) }
    $sb = @(for ($i = 0; $i -lt $items.Count; $i++) { [Text.StringBuilder]::new() })
    foreach ($s in $segs) { [void]$sb[$s.Item].Append($s.Lead).Append($s.Result).Append($s.Trail) }
    return , [string[]]@($sb | ForEach-Object { $_.ToString() })
}

# Web-page code that an email shows as TEXT (&lt;td style=...&gt;). One newsletter had 44,000 characters
# of it under 5,700 of real text. Only real HTML tag names count, and only when what follows looks like a
# tag, so "a &lt; b", "&lt;name&gt;" and "&lt;jan@example.nl&gt;" are still treated as ordinary text.
$script:CodeTags = 'html|head|body|title|meta|link|base|style|script|div|span|p|br|hr|a|b|i|u|s|em|strong|small|big|sub|sup|font|center|img|table|thead|tbody|tfoot|tr|td|th|caption|colgroup|col|ul|ol|li|dl|dt|dd|h[1-6]|pre|code|blockquote|button|form|input|label|section|article|header|footer|main|nav|aside|figure|picture|source|svg|path|video|iframe|xml|[ovwm]:\w+'
$script:CodeAsText = '(?is)&lt;!--.*?--&gt;|&lt;(style|script|head)\b(?:(?!&lt;).)*?&gt;.*?&lt;/\1\s*&gt;|&lt;!(?:doctype|\[)(?:(?!&lt;).)*?&gt;|&lt;/?(?:' + $script:CodeTags + ')(?:\s*/?&gt;|\s+[\w:-]+\s*=(?:(?!&lt;).)*?&gt;)'

function Get-CodeRanges($parts) {
    # Office turns the links inside such code into real <a> tags, which cuts one shown tag over several
    # parts. So look at all the text joined together. Returns {part number: list of start, end}.
    $sb = [Text.StringBuilder]::new(); $at = @{}
    for ($i = 0; $i -lt $parts.Count; $i++) { if ($parts[$i].IsText) { $at[$i] = $sb.Length; [void]$sb.Append($parts[$i].Text) } }
    $found = [regex]::Matches($sb.ToString(), $script:CodeAsText)
    $ranges = @{}
    if ($found.Count -eq 0) { return $ranges }
    $n = 0
    for ($i = 0; $i -lt $parts.Count; $i++) {
        if (-not $parts[$i].IsText) { continue }
        $from = $at[$i]; $to = $from + $parts[$i].Text.Length
        while ($n -lt $found.Count -and ($found[$n].Index + $found[$n].Length) -le $from) { $n++ }
        $list = New-Object System.Collections.Generic.List[object]
        for ($k = $n; $k -lt $found.Count -and $found[$k].Index -lt $to; $k++) {
            $list.Add(@([Math]::Max($found[$k].Index, $from) - $from; [Math]::Min($found[$k].Index + $found[$k].Length, $to) - $from))
        }
        if ($list.Count) { $ranges[$i] = $list }
    }
    return $ranges
}

function Convert-HtmlLanguage([string]$html) {
    $t0 = Get-Date
    $parts = Split-HtmlParts $html
    $code = Get-CodeRanges $parts; $skipped = 0
    # Slots: text between tags; alt/title values (Word text boxes arrive as <img alt="Text Box: ...">,
    # which the browser shows when the image is missing); the <title> inside <head>.
    $slots = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $parts.Count; $i++) {
        $p = $parts[$i].Text
        if ($parts[$i].IsText) {
            $pos = 0
            $cuts = New-Object System.Collections.Generic.List[object]
            if ($code.ContainsKey($i)) { $cuts.AddRange($code[$i]) }
            $cuts.Add(@($p.Length, $p.Length))
            foreach ($r in $cuts) {
                $len = $r[0] - $pos
                # Decode first: "&nbsp;" has letters in its name but nothing to translate.
                if ($len -gt 0 -and [Net.WebUtility]::HtmlDecode($p.Substring($pos, $len)) -match '\p{L}') { $slots.Add(@{ Part = $i; Start = $pos; Len = $len }) }
                $skipped += $r[1] - $r[0]; $pos = $r[1]
            }
            continue
        }
        if ($p -match '(?is)^<head\b') {
            $m = [regex]::Match($p, '(?is)<title[^>]*>(.*?)</title>')
            if ($m.Success -and $m.Groups[1].Value -match '\p{L}') { $slots.Add(@{ Part = $i; Start = $m.Groups[1].Index; Len = $m.Groups[1].Length }) }
            continue
        }
        if ($p -match '^<(!--|style|script)') { continue }
        foreach ($m in [regex]::Matches($p, '(?i)\s(?:alt|title)\s*=\s*(?:"([^"]*)"|''([^'']*)'')')) {
            $g = if ($m.Groups[1].Success) { $m.Groups[1] } else { $m.Groups[2] }
            if ($g.Value -match '\p{L}') { $slots.Add(@{ Part = $i; Start = $g.Index; Len = $g.Length }) }
        }
    }
    if ($skipped) { Write-LotLog "  left $skipped characters of web-page code untranslated" }
    if ($slots.Count -eq 0) { return $html }
    $send = @($slots | ForEach-Object { $parts[$_.Part].Text.Substring($_.Start, $_.Len).Trim() })
    $got = Invoke-TranslateModel $send
    # apply right-to-left within each part so offsets stay valid
    $order = 0..($slots.Count - 1) | Sort-Object @{ Expression = { $slots[$_].Part } }, @{ Expression = { $slots[$_].Start }; Descending = $true }
    foreach ($j in $order) {
        $s = $slots[$j]; $txt = $parts[$s.Part].Text
        $orig = $txt.Substring($s.Start, $s.Len)
        $lead = [regex]::Match($orig, '^\s*').Value; $trail = [regex]::Match($orig, '\s*$').Value
        $new = [string]$got[$j]
        # The model sometimes turns &lt; into a real "<", which would make text from the email into live HTML.
        if (-not $orig.Contains("<")) { $new = $new.Replace("<", "&lt;") }
        if (-not $orig.Contains(">")) { $new = $new.Replace(">", "&gt;") }
        if (-not $parts[$s.Part].IsText) { $new = $new -replace '"', '&quot;' }
        $parts[$s.Part].Text = $txt.Substring(0, $s.Start) + $lead + $new + $trail + $txt.Substring($s.Start + $s.Len)
    }
    Write-LotLog ("  translated {0} pieces ({1} chars) in {2:N1} s" -f $send.Count, ($send -join '').Length, ((Get-Date) - $t0).TotalSeconds)
    return (($parts | ForEach-Object { $_.Text }) -join '')
}
