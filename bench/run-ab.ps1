# A/B harness: drives a local llama-server with the exact request the Clavo AI ghost sends
# (same prompt template, same fields, same values as src/AiGhost.ahk), CPU only, and records
# every sample so medians and worst cases can be computed from raw data.
param(
    [Parameter(Mandatory)][string]$ModelName,
    [Parameter(Mandatory)][string]$ModelPath,
    [Parameter(Mandatory)][string]$ServerExe,
    [Parameter(Mandatory)][string]$PromptsPath,
    [Parameter(Mandatory)][string]$OutPath,
    [int]$Port = 8089,
    [int]$MaxWords = 15,
    [int]$Threads = 4,
    [int]$ContextLen = 2048,
    [int]$NPredict = 38,
    [string]$FimProbesPath = "",
    [switch]$RawPrompt
)

$ErrorActionPreference = "Stop"

function BuildPrompt([string]$context, [string]$typed, [int]$maxWords) {
    $p = "Continue the user's text with at most $maxWords words. Reply with only the continuation: no quotes, no explanation, no repetition of the user's text."
    if ($context -ne "") { $p += "`nContext: $context" }
    $p += "`nUser text: $typed`nContinuation:"
    return $p
}

$logOut = "$OutPath.server.out.txt"
$logErr = "$OutPath.server.err.txt"
Write-Host "== $ModelName : $([System.IO.Path]::GetFileName($ModelPath)) =="

$srv = Start-Process $ServerExe -ArgumentList "-m","$ModelPath","--host","127.0.0.1","--port","$Port","-c","$ContextLen","-t","$Threads" `
    -PassThru -RedirectStandardOutput $logOut -RedirectStandardError $logErr

$ready = $false
for ($i = 0; $i -lt 180; $i++) {
    try { $h = Invoke-RestMethod "http://127.0.0.1:$Port/health" -TimeoutSec 2; if ($h.status -eq "ok") { $ready = $true; break } } catch {}
    Start-Sleep 1
}
if (-not $ready) {
    Write-Host "SERVER NOT READY for $ModelName"
    Get-Content $logErr -Tail 40 -ErrorAction SilentlyContinue
    Stop-Process -Id $srv.Id -Force -ErrorAction SilentlyContinue
    exit 1
}
Write-Host "server ready after $i s (pid $($srv.Id))"

try {
    $proc = Get-Process -Id $srv.Id
    $ramLoad = $proc.WorkingSet64
    Write-Host ("RAM after load: {0:N0} MB" -f ($ramLoad / 1MB))

    $items = Get-Content $PromptsPath -Raw | ConvertFrom-Json
    $results = @()
    $warm = $null

    $runOne = {
        param($prompt)
        $body = @{ prompt = $prompt; n_predict = $NPredict; temperature = 0.2; cache_prompt = $true; stream = $false; stop = @("`n") } | ConvertTo-Json -Compress
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = $null; $err = ""
        try { $r = Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$Port/completion" -ContentType 'application/json' -Body $body -TimeoutSec 120 }
        catch { $err = "$($_.Exception.Message) $($_.ErrorDetails.Message)" }
        $sw.Stop()
        $content = ""; $tps = 0; $pms = 0; $pn = 0
        if ($r) { $content = [string]$r.content; $tps = [double]$r.timings.predicted_per_second; $pms = [double]$r.timings.predicted_ms; $pn = [int]$r.timings.predicted_n }
        return [pscustomobject]@{ content = $content; ms = [int]$sw.Elapsed.TotalMilliseconds; tps = $tps; predicted_ms = $pms; predicted_n = $pn; error = $err }
    }

    # one warm-up request (model already loaded; this excludes the very first graph build)
    if ($RawPrompt) { $warmPrompt = $items[0].prompt } else { $warmPrompt = BuildPrompt $items[0].context $items[0].typed $MaxWords }
    $warm = & $runOne $warmPrompt
    Write-Host ("warmup: {0} ms, {1} tok/s" -f $warm.ms, [math]::Round($warm.tps, 1))

    foreach ($it in $items) {
        if ($RawPrompt) { $prompt = [string]$it.prompt } else { $prompt = BuildPrompt ([string]$it.context) ([string]$it.typed) $MaxWords }
        $o = & $runOne $prompt
        $results += [pscustomobject]@{
            label       = [string]$it.label
            surface     = ($it.PSObject.Properties.Name -contains "surface") ? [string]$it.surface : "fim"
            typed       = ($it.PSObject.Properties.Name -contains "typed") ? [string]$it.typed : ""
            context     = ($it.PSObject.Properties.Name -contains "context") ? [string]$it.context : ""
            prompt      = $prompt
            content     = $o.content
            ms          = $o.ms
            tps         = $o.tps
            predicted_ms = $o.predicted_ms
            predicted_n = $o.predicted_n
            error       = $o.error
        }
        Write-Host ("{0,-12} {1,-8} {2,5} ms  {3,6:N1} tok/s  n={4,3}  {5}" -f $it.label, $results[-1].surface, $o.ms, $o.tps, $o.predicted_n, ($o.content -replace "`n", " "))
    }

    # Fill-in-the-middle probes against the SAME live server (no second model load).
    $fim = @()
    if ($FimProbesPath -ne "") {
        Write-Host "== FIM probes: $FimProbesPath =="
        $fimItems = Get-Content $FimProbesPath -Raw | ConvertFrom-Json
        foreach ($fp in $fimItems) {
            $o = & $runOne ([string]$fp.prompt)
            $fim += [pscustomobject]@{ label = [string]$fp.label; prompt = [string]$fp.prompt; content = $o.content; ms = $o.ms; tps = $o.tps; predicted_n = $o.predicted_n; error = $o.error }
            Write-Host ("{0,-14} {1,5} ms  {2,6:N1} tok/s  {3}" -f $fp.label, $o.ms, $o.tps, ($o.content -replace "`n", " "))
        }
    }

    $proc = Get-Process -Id $srv.Id
    $ramPeak = $proc.PeakWorkingSet64
    Write-Host ("RAM peak: {0:N0} MB" -f ($ramPeak / 1MB))

    [pscustomobject]@{
        model        = $ModelName
        modelFile    = [System.IO.Path]::GetFileName($ModelPath)
        modelBytes   = (Get-Item $ModelPath).Length
        threads      = $Threads
        contextLen   = $ContextLen
        nPredict     = $NPredict
        maxWords     = $MaxWords
        rawPrompt    = [bool]$RawPrompt
        ramLoadBytes = $ramLoad
        ramPeakBytes = $ramPeak
        warmupMs     = $warm.ms
        warmupTps    = $warm.tps
        samples      = $results
        fimSamples   = $fim
    } | ConvertTo-Json -Depth 6 | Out-File $OutPath -Encoding utf8
    Write-Host "wrote $OutPath"
}
finally {
    Stop-Process -Id $srv.Id -Force -ErrorAction SilentlyContinue
    Start-Sleep 3
}
