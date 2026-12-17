# Builds Clavo-Setup-<version>.exe from source. Needs: .NET 8 SDK, NSIS 3 (makensis), and the
# pinned AutoHotkey v2 zip (downloaded here, never committed).
#   pwsh installer\build.ps1 [-Version 0.2.0] [-NsisDir "C:\Program Files (x86)\NSIS"]
param(
    [string]$Version = "0.2.0",
    [string]$NsisDir = "C:\Program Files (x86)\NSIS",
    [string]$AhkVersion = "2.0.34",
    [string]$AhkSha256 = ""
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$payload = Join-Path $PSScriptRoot "payload"
if (Test-Path $payload) { Remove-Item -Recurse -Force $payload }
New-Item -ItemType Directory -Force $payload | Out-Null

Write-Host "== publish shell (win-x64, self-contained)"
dotnet publish (Join-Path $root "shell\PromptPocket.Shell.csproj") -c Release -r win-x64 `
    --self-contained true -p:PublishSingleFile=true -o (Join-Path $payload "bin")
if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed" }

Write-Host "== payload"
Copy-Item (Join-Path $payload "bin\*") $payload -Recurse -Force
Remove-Item -Recurse -Force (Join-Path $payload "bin")
Copy-Item (Join-Path $root "ui") (Join-Path $payload "ui") -Recurse -Force
Copy-Item (Join-Path $root "src") (Join-Path $payload "src") -Recurse -Force
Copy-Item (Join-Path $root "PromptPocket.ahk") $payload
Copy-Item (Join-Path $root "NOTICE") $payload
Copy-Item (Join-Path $root "LICENSE") $payload
New-Item -ItemType Directory -Force (Join-Path $payload "lib") | Out-Null
Copy-Item (Join-Path $root "lib\sqlite3.dll") (Join-Path $payload "lib")

Write-Host "== AutoHotkey $AhkVersion (GPL-2.0, runs the engine)"
$zip = Join-Path $env:TEMP "AutoHotkey_$AhkVersion.zip"
if (-not (Test-Path $zip)) {
    Invoke-WebRequest "https://github.com/AutoHotkey/AutoHotkey/releases/download/v$AhkVersion/AutoHotkey_$AhkVersion.zip" -OutFile $zip
}
if ($AhkSha256 -ne "") {
    $got = (Get-FileHash $zip -Algorithm SHA256).Hash
    if ($got -ne $AhkSha256) { throw "AutoHotkey zip hash mismatch: $got" }
}
Expand-Archive -Force $zip (Join-Path $env:TEMP "ahk-$AhkVersion")
Copy-Item (Join-Path $env:TEMP "ahk-$AhkVersion\AutoHotkey64.exe") $payload

Write-Host "== makensis"
$mk = Join-Path $NsisDir "makensis.exe"
if (-not (Test-Path $mk)) { throw "makensis not found at $mk (pass -NsisDir)" }
Push-Location $PSScriptRoot
& $mk "/DVERSION=$Version" Clavo.nsi
$code = $LASTEXITCODE
Pop-Location
if ($code -ne 0) { throw "makensis failed" }
Write-Host "== built $(Join-Path $PSScriptRoot "Clavo-Setup-$Version.exe")"
