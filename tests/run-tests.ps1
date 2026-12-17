# Runs one AHK test script with a hard time limit and no way to hang the job.
#
# Why this exists: AutoHotkey shows a modal dialog on an unhandled error, and in CI a
# dialog nobody can dismiss is indistinguishable from a deadlock. A whole windows job was
# lost that way. So the script's output is captured, the process is killed if it outlives
# the limit, and the exit code is either the script's own or 124 for "hung".
#
#   pwsh tests\run-tests.ps1 -Script tests\unit.ahk -TimeoutSec 240
param(
    [Parameter(Mandatory)][string]$Script,
    [int]$TimeoutSec = 180,
    [string]$Ahk = "",
    [string]$Results = ""
)
$ErrorActionPreference = "Stop"
if ($Ahk -eq "") { $Ahk = Join-Path $PWD "ahk\AutoHotkey64.exe" }
if (-not (Test-Path $Ahk)) { throw "AutoHotkey not found at $Ahk" }

$name = [IO.Path]::GetFileNameWithoutExtension($Script)
# Write the captured output where the workflow can upload it: RUNNER_TEMP when we are in
# Actions, the user's TEMP otherwise. Without this the files land in the runner's user temp
# and the artifact step never sees them.
$capture = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { $env:TEMP }
$out = Join-Path $capture "$name.stdout.txt"
$err = Join-Path $capture "$name.stderr.txt"
Remove-Item $out, $err -ErrorAction SilentlyContinue

Write-Host "== $Script (limit ${TimeoutSec}s)"
$p = Start-Process -FilePath $Ahk -ArgumentList "/ErrorStdOut", $Script -PassThru -NoNewWindow `
    -RedirectStandardOutput $out -RedirectStandardError $err

if (-not $p.WaitForExit($TimeoutSec * 1000)) {
    Write-Host "HUNG: $Script did not finish in ${TimeoutSec}s, killing it"
    try { $p.Kill($true) } catch { try { $p.Kill() } catch {} }
    Start-Sleep 2
}

Write-Host "--- stdout"
if (Test-Path $out) { Get-Content $out }
Write-Host "--- stderr"
if (Test-Path $err) { Get-Content $err }
if ($Results -ne "" -and (Test-Path $Results)) {
    Write-Host "--- $Results"
    Get-Content $Results
}

# Keep the captured output next to the results file, so the artifacts carry it even when
# the job fails before its upload step runs.
$dest = Split-Path -Parent (Resolve-Path $Script)
Copy-Item $out (Join-Path $dest "$name.stdout.txt") -ErrorAction SilentlyContinue
Copy-Item $err (Join-Path $dest "$name.stderr.txt") -ErrorAction SilentlyContinue

if (-not $p.HasExited) { Write-Host "STILL RUNNING after kill"; exit 124 }
if ($p.ExitCode -eq 124) { exit 124 }
if ($p.ExitCode -ne 0) { Write-Host "FAILED with exit code $($p.ExitCode)"; exit $p.ExitCode }
Write-Host "ok: $Script"
exit 0
