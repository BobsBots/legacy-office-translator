#Requires -Version 7
# list-models.ps1 - live list of OpenRouter models suited to this job (cheap, fast, instruction-following),
# with current prices. Prices change; this asks OpenRouter now rather than trusting a table.
#   -All        show every model, not just the shortlist
#   -Try <id>   translate samples\sample-nl.html with that model and report time, cost and result
#               (does not change your config; one small paid call)
param([switch]$All, [string]$Try)
. (Join-Path $PSScriptRoot 'src\common.ps1')
$cfg = Get-LotConfig
$headers = @{}
if (Test-Path -LiteralPath $cfg.apiKeyFile) { $headers.Authorization = 'Bearer ' + (Get-Content -LiteralPath $cfg.apiKeyFile -Raw).Trim() }

if ($Try) {
    . (Join-Path $PSScriptRoot 'src\translator-core.ps1')
    $script:Config = $cfg.PSObject.Copy(); $script:Config.model = $Try
    New-Item -ItemType Directory -Force -Path $script:DataDir | Out-Null
    if (-not (Test-Path $script:CostFile)) { Set-Content $script:CostFile 'time,generation_id,model,prompt_tokens,completion_tokens,cost_usd' }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $out = Convert-HtmlLanguage (Get-Content (Join-Path $PSScriptRoot 'samples\sample-nl.html') -Raw)
    $last = Import-Csv $script:CostFile | Select-Object -Last 1
    Write-Host ("{0}: {1:N1} s, cost {2}" -f $Try, $sw.Elapsed.TotalSeconds, $last.cost_usd)
    Write-Host (($out -replace '(?is)<head.*?</head>', '' -replace '<[^>]+>', ' ' -replace '\s+', ' ').Trim())
    Write-Host ("title: " + [regex]::Match($out, '(?is)<title>(.*?)</title>').Groups[1].Value)
    Write-Host ("alt:   " + [regex]::Match($out, 'alt="([^"]*)"').Groups[1].Value)
    return
}

$m = (Invoke-RestMethod -Uri 'https://openrouter.ai/api/v1/models' -Headers $headers -TimeoutSec 30).data
$short = '^(anthropic/claude-haiku|google/gemini-[0-9.]+-flash|openai/gpt-[0-9.]+-mini|mistralai/mistral-small|deepseek/deepseek-chat|qwen/qwen[0-9.]*-[0-9]+b)'
$m | Where-Object { $All -or ($_.id -match $short -and $_.id -notmatch 'image|audio|vision|:free|:batch') } |
    Select-Object id, @{ n = 'in $/M'; e = { '{0:N2}' -f ([double]$_.pricing.prompt * 1e6) } }, @{ n = 'out $/M'; e = { '{0:N2}' -f ([double]$_.pricing.completion * 1e6) } },
                  @{ n = '~$/email'; e = { '{0:N4}' -f (3000 * [double]$_.pricing.prompt + 3000 * [double]$_.pricing.completion) } } |
    Sort-Object { [double]$_.'out $/M' } | Format-Table -AutoSize
Write-Host "Current model: $($cfg.model). Change it in $(Join-Path $script:DataDir 'config.json'), or test one first with: .\list-models.ps1 -Try <id>"
Write-Host '~$/email assumes ~3000 tokens each way (a typical newsletter); short emails cost much less.'
