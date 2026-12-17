# Harness probe: three processes, one run, to separate "an include kills the load" from
# "the harness kills the load". Every probe appends a START line before it launches and an
# END line after it settles, so a killed probe still says where it got to.
#
#   pwsh tests\harness-probe.ps1                 # the three probes below
#   pwsh tests\harness-probe.ps1 -Extra          # plus the include-order pair
#   pwsh tests\harness-probe.ps1 -TimeoutSec 45 -Log tests\harness-probe.log
#
# The include lines are read from tests\unit.ahk itself, so the probes always carry exactly
# the includes the real suite carries, in the real suite's order.
#
#   probe 1  the includes, no Harness call, a bare exit      -> does any include kill the load?
#   probe 2  _harness.ahk + Harness() + one Say, no src      -> does the harness kill the load?
#   probe 3  the includes + Harness() + one Say              -> the combination the suite uses
#
#   -Extra:
#   probe 4  the includes with Engine moved last + Harness()  -> is include order the trigger?
#   probe 5  the includes + _harness.ahk, no Harness call     -> is the file or the call the trigger?
#
# Diagnostic, not a test: exits 0 whatever the probes find.
param(
    [string]$Script = "tests\unit.ahk",
    [int]$TimeoutSec = 60,
    [string]$Ahk = "",
    [string]$Log = "tests\harness-probe.log",
    [switch]$Extra
)
$ErrorActionPreference = "Stop"
if (-not (Test-Path $Script)) { throw "no such script: $Script" }
if ($Ahk -eq "") { $Ahk = Join-Path $PWD "ahk\AutoHotkey64.exe" }
if (-not (Test-Path $Ahk)) { throw "AutoHotkey not found at $Ahk (pass -Ahk)" }

$dir = Split-Path -Parent (Resolve-Path $Script).Path
$all = @(Get-Content -LiteralPath $Script | Where-Object { $_ -match '^#Include ' })
$harnessLine = @($all | Where-Object { $_ -match '_harness\.ahk' })
$srcLines = @($all | Where-Object { $_ -notmatch '_harness\.ahk' })
$engineLine = @($srcLines | Where-Object { $_ -match '\\Engine\.ahk' })
$srcNoEngine = @($srcLines | Where-Object { $_ -notmatch '\\Engine\.ahk' })

Set-Content -LiteralPath $Log -Value ("harness probe of {0} ({1} src includes) at {2}" -f $Script, $srcLines.Count, (Get-Date -Format o))

function Probe([string]$tag, [string[]]$lines, [string]$say) {
    $probe = Join-Path $dir "_hp-$tag.ahk"
    $out = Join-Path $env:TEMP "_hp-$tag.stdout.txt"
    $err = Join-Path $env:TEMP "_hp-$tag.stderr.txt"
    Remove-Item $out, $err -ErrorAction SilentlyContinue
    $text = "#Requires AutoHotkey v2.0`r`n" + (($lines -join "`r`n")) + "`r`n"
    if ($say -ne "") { $text += "Say(`"$say`")`r`n" }
    $text += "ExitApp(0)`r`n"
    Set-Content -LiteralPath $probe -Value $text -Encoding UTF8

    Add-Content -LiteralPath $Log -Value ("START $tag lines=$($lines.Count) say=[$say]")
    $p = Start-Process -FilePath $Ahk -ArgumentList "/ErrorStdOut", $probe -PassThru -NoNewWindow `
        -RedirectStandardOutput $out -RedirectStandardError $err
    $timedOut = $false
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
        $timedOut = $true
        try { $p.Kill($true) } catch { try { $p.Kill() } catch {} }
        Start-Sleep -Milliseconds 500
    }
    try { $p.Refresh() } catch {}

    $stdout = @()
    if (Test-Path $out) { $stdout = @(Get-Content $out) }
    $joined = ($stdout -join "`n")
    $rc = -1
    $verdict = "unknown"
    if ($timedOut) {
        $verdict = "hangs"
    } elseif ($p.HasExited) {
        $rc = $p.ExitCode
        if ($rc -ne 0) { $verdict = "fails" }
        elseif ($say -eq "") { $verdict = "loads" }
        elseif ($joined -match [regex]::Escape($say)) { $verdict = "loads-and-ran" }
        else { $verdict = "loads-no-output" }
    }
    $tail = ""
    if ($stdout.Count -gt 0) { $tail = ($stdout | Select-Object -Last 1) }
    Add-Content -LiteralPath $Log -Value ("END   $tag verdict=$verdict rc=$rc last=[$tail]")

    if (Test-Path $out) { Copy-Item $out (Join-Path $dir "_hp-$tag.stdout.txt") -Force }
    if (Test-Path $err) { Copy-Item $err (Join-Path $dir "_hp-$tag.stderr.txt") -Force }
    Remove-Item $probe -ErrorAction SilentlyContinue
}

Probe "p1-includes-only" $srcLines ""
Probe "p2-harness-only" ($harnessLine + 'Harness(A_ScriptDir "\_hp-p2-results.txt")') "probe2"
Probe "p3-includes-harness" ($srcLines + $harnessLine + 'Harness(A_ScriptDir "\_hp-p3-results.txt")') "probe3"

if ($Extra) {
    Probe "p4-engine-last" ($srcNoEngine + $engineLine + $harnessLine + 'Harness(A_ScriptDir "\_hp-p4-results.txt")') "probe4"
    Probe "p5-includes-harnessfile-only" ($srcLines + $harnessLine) "probe5"
}

Write-Host "--- $Log"
Get-Content -LiteralPath $Log
exit 0
