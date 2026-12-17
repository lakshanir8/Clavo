# Group probe: finds the exact statement where a test script dies, in one shot, with no
# editing between probes.
#
# Why: tests\unit.ahk dies at load with a modal dialog and prints nothing, and a modal dialog
# in CI is indistinguishable from a deadlock. This script builds the file UP from its head to
# each section marker ('; --- ' lines), runs every build as its own process with a hard
# timeout, and appends two lines per probe to a log: one when it starts, one when it ends.
# The first probe that does not come back cleanly names the group that kills it.
#
#   pwsh tests\group-probe.ps1
#   pwsh tests\group-probe.ps1 -Script tests\unit.ahk -TimeoutSec 45 -Log tests\group-probe.log
#
# This is a diagnostic, not a test: it exits 0 when it ran, whatever the probes found.
param(
    [string]$Script = "tests\unit.ahk",
    [int]$TimeoutSec = 60,
    [string]$Ahk = "",
    [string]$Log = "tests\group-probe.log"
)
$ErrorActionPreference = "Stop"
if (-not (Test-Path $Script)) { throw "no such script: $Script" }
if ($Ahk -eq "") { $Ahk = Join-Path $PWD "ahk\AutoHotkey64.exe" }
if (-not (Test-Path $Ahk)) { throw "AutoHotkey not found at $Ahk (pass -Ahk)" }

$full = (Resolve-Path $Script).Path
$dir = Split-Path -Parent $full
$lines = Get-Content -LiteralPath $full
Set-Content -LiteralPath $Log -Value ("group probe of {0} ({1} lines, {2} s per probe) at {3}" -f $Script, $lines.Count, $TimeoutSec, (Get-Date -Format o))

# every section marker, plus the end of the file
$bounds = @()
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match '^; --- ') { $bounds += ($i + 1) }
}
$bounds += $lines.Count

$n = 0
foreach ($upto in $bounds) {
    $n++
    $tag = "g$n"
    $resName = "_probe-$tag-results.txt"
    $probe = Join-Path $dir ("_probe-$tag.ahk")
    $out = Join-Path $env:TEMP "_probe-$tag.stdout.txt"
    $err = Join-Path $env:TEMP "_probe-$tag.stderr.txt"
    Remove-Item $out, $err -ErrorAction SilentlyContinue

    $head = ($lines[0..($upto - 1)] -join "`r`n")
    $head = [regex]::Replace($head, '(?m)^Harness\(.*\)\s*$', ('Harness(A_ScriptDir "\' + $resName + '")'))
    $probeText = $head + "`r`nSay(`"reached $upto`")`r`nDone()`r`n"
    Set-Content -LiteralPath $probe -Value $probeText -Encoding UTF8

    $marker = ""
    if ($upto -le $lines.Count) { $marker = $lines[$upto - 1] }
    Add-Content -LiteralPath $Log -Value ("START $tag upto=line$upto :: $marker")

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
    if (Test-Path $out) { $stdout = Get-Content $out }
    $last = ""
    if ($stdout.Count -gt 0) { $last = ($stdout | Where-Object { $_ -match 'reached|passed=|FAIL|CRASH|harness' } | Select-Object -Last 1) }

    $verdict = "unknown"
    $rc = -1
    if ($timedOut) {
        $verdict = "hangs"
    } elseif ($p.HasExited) {
        $rc = $p.ExitCode
        if ($rc -eq 0 -and ($stdout -join "`n") -match "reached $upto") { $verdict = "loads" }
        elseif ($rc -eq 0) { $verdict = "loads-no-marker" }
        else { $verdict = "fails" }
    }
    Add-Content -LiteralPath $Log -Value ("END   $tag upto=line$upto verdict=$verdict rc=$rc last=[$last]")

    # keep the probe's own output beside the log so a later read has it without rerunning
    if (Test-Path $out) { Copy-Item $out (Join-Path $dir ("_probe-$tag.stdout.txt")) -Force }
    if (Test-Path $err) { Copy-Item $err (Join-Path $dir ("_probe-$tag.stderr.txt")) -Force }
    Remove-Item $probe -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $dir $resName) -ErrorAction SilentlyContinue
}

Write-Host "--- $Log"
Get-Content -LiteralPath $Log
exit 0
