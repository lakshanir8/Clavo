@echo off
rem Clavo PC test launcher.
rem Starts the shell (Clavo.exe) and the engine (AutoHotkey64.exe running
rem PromptPocket.ahk) from this folder. Nothing is installed, nothing is
rem downloaded, and nothing outside this folder is written except Clavo's
rem own data in %APPDATA%\PromptPocket.
setlocal
cd /d "%~dp0"
start "" Clavo.exe --engine AutoHotkey64.exe --engine-args "PromptPocket.ahk --headless"
endlocal
