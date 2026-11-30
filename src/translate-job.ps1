# translate-job.ps1 - one background translation, started by service.ps1.
# Reads jobs\<Id>.in.html, writes jobs\<Id>.out.html (atomically) or jobs\<Id>.err.txt.
param([Parameter(Mandatory)][string]$Id)
. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'translator-core.ps1')
$script:Config = Get-LotConfig
try {
    $html = Get-Content -LiteralPath (Join-Path $script:JobsDir "$Id.in.html") -Raw -Encoding utf8
    $out = Convert-HtmlLanguage $html
    $tmp = Join-Path $script:JobsDir "$Id.out.tmp"
    Set-Content -LiteralPath $tmp -Value $out -Encoding utf8 -NoNewline
    Move-Item -LiteralPath $tmp -Destination (Join-Path $script:JobsDir "$Id.out.html") -Force
    Write-LotLog "  [$Id] done"
}
catch {
    Set-Content -LiteralPath (Join-Path $script:JobsDir "$Id.err.txt") -Value $_.Exception.Message -Encoding utf8
    Write-LotLog ("  [{0}] FAILED: {1}" -f $Id, $_.Exception.Message)
}
