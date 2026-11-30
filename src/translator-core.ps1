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

function Invoke-TranslateModel([string[]]$items) {
    $cfg = $script:Config
    $isOpenRouter = $cfg.endpoint -match 'openrouter\.ai'
    if ($isOpenRouter -and $cfg.dailySpendCapUsd -gt 0) {
        $spent = Get-SpendToday
        if ($spent -ge $cfg.dailySpendCapUsd) { throw ("Daily spending cap reached: `${0:N4} of `${1:N2} today. Raise dailySpendCapUsd in config.json to continue." -f $spent, $cfg.dailySpendCapUsd) }
    }
    $headers = @{ 'X-Title' = 'Legacy Office Translator' }
    if (Test-Path -LiteralPath $cfg.apiKeyFile) { $headers.Authorization = 'Bearer ' + (Get-Content -LiteralPath $cfg.apiKeyFile -Raw).Trim() }
    elseif ($isOpenRouter) { throw "No API key file at $($cfg.apiKeyFile)" }

    # A NUMBERED object, not an array: with an array the model once merged two neighbouring
    # fragments (24 back for 25 sent) and positions could no longer be trusted.
    $obj = [ordered]@{}; for ($i = 0; $i -lt $items.Count; $i++) { $obj["$i"] = $items[$i] }
    $sys = "Translate every value of the JSON object into $($cfg.targetLanguage). The values are consecutive fragments of one email, split where HTML tags were, so a sentence may continue into the next key: translate in context, but NEVER merge or split keys: return exactly the same keys, each with the translation of its own fragment only (a fragment may translate to a partial sentence). Leave HTML entities (like &nbsp; &amp; &#13;&#10;) as they are. Leave names, addresses, URLs, numbers and dates' digits unchanged. If a fragment is already in $($cfg.targetLanguage), return it unchanged. Return ONLY the JSON object."
    $req = @{
        model           = $cfg.model
        messages        = @(@{ role = 'system'; content = $sys }, @{ role = 'user'; content = (ConvertTo-Json -InputObject $obj -Compress) })
        response_format = @{ type = 'json_object' }
    }
    if ($isOpenRouter) { $req.usage = @{ include = $true } }
    $body = $req | ConvertTo-Json -Depth 6

    # A PENDING row BEFORE the call: a call that is killed mid-flight is still billed but never
    # returns its cost. A PENDING row without a matching cost row = check the provider's meter.
    Add-Content -LiteralPath $script:CostFile -Value ('{0:yyyy-MM-dd HH:mm:ss},PENDING,{1},{2} pieces,,' -f (Get-Date), $cfg.model, $items.Count)
    $r = Invoke-RestMethod -Uri $cfg.endpoint -Method Post -TimeoutSec 90 -Headers $headers `
        -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body))
    $u = $r.usage
    $cost = if ($null -ne $u.cost) { $u.cost } else { '' }
    Add-Content -LiteralPath $script:CostFile -Value ('{0:yyyy-MM-dd HH:mm:ss},{1},{2},{3},{4},{5}' -f (Get-Date), $r.id, $r.model, $u.prompt_tokens, $u.completion_tokens, $cost)
    Write-LotLog ("  model call: id {0}, model {1}, tokens {2}/{3}, cost {4}" -f $r.id, $r.model, $u.prompt_tokens, $u.completion_tokens, $cost)

    $txt = [string]$r.choices[0].message.content
    $txt = $txt -replace '^\s*```(?:json)?\s*', '' -replace '\s*```\s*$', ''
    $res = ConvertFrom-Json -InputObject $txt -AsHashtable
    # A key the model dropped keeps the ORIGINAL text, instead of failing the whole email.
    $out = New-Object string[] $items.Count; $missing = 0
    for ($i = 0; $i -lt $items.Count; $i++) {
        if ($res.ContainsKey("$i") -and "$($res["$i"])".Length -gt 0) { $out[$i] = [string]$res["$i"] } else { $out[$i] = $items[$i]; $missing++ }
    }
    if ($missing) { Write-LotLog ("  model dropped {0} of {1} pieces; those stay untranslated" -f $missing, $items.Count) }
    return , $out
}

function Convert-HtmlLanguage([string]$html) {
    $t0 = Get-Date
    $parts = Split-HtmlParts $html
    # Slots: text between tags; alt/title values (Word text boxes arrive as <img alt="Text Box: ...">,
    # which the browser shows when the image is missing); the <title> inside <head>.
    $slots = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $parts.Count; $i++) {
        $p = $parts[$i].Text
        if ($parts[$i].IsText) {
            if ($p -match '\p{L}') { $slots.Add(@{ Part = $i; Start = 0; Len = $p.Length }) }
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
        if (-not $parts[$s.Part].IsText) { $new = $new -replace '"', '&quot;' }
        $parts[$s.Part].Text = $txt.Substring(0, $s.Start) + $lead + $new + $trail + $txt.Substring($s.Start + $s.Len)
    }
    Write-LotLog ("  translated {0} pieces ({1} chars) in {2:N1} s" -f $send.Count, ($send -join '').Length, ((Get-Date) - $t0).TotalSeconds)
    return (($parts | ForEach-Object { $_.Text }) -join '')
}
