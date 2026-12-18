; Clavo installer (NSIS 3, Unicode, per-user: no admin prompt, nothing outside %LOCALAPPDATA%).
; Built by installer\build.ps1, which publishes the shell and assembles payload\ first.
Unicode true
!define APPNAME "Clavo"
; build.ps1 passes /DVERSION, so this is only the default for a direct run: defining it twice
; aborts makensis with "VERSION already defined".
!ifndef VERSION
!define VERSION "0.2.0"
!endif
!define PUBLISHER "Lakshan"
!define UNKEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\Clavo"

Name "${APPNAME} ${VERSION}"
BrandingText "${APPNAME} ${VERSION}"
OutFile "Clavo-Setup-${VERSION}.exe"
InstallDir "$LOCALAPPDATA\Programs\Clavo"
InstallDirRegKey HKCU "Software\Clavo" "InstallDir"
RequestExecutionLevel user
SetCompressor /SOLID lzma
SetCompressorDictSize 32

!include "MUI2.nsh"
!include "LogicLib.nsh"
!include "FileFunc.nsh"

!define MUI_ABORTWARNING
!define MUI_FINISHPAGE_RUN "$INSTDIR\Clavo.exe"
!define MUI_FINISHPAGE_RUN_TEXT "Start Clavo"
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_COMPONENTS
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"

Section "Clavo (required)" SecCore
  SectionIn RO
  SetOutPath "$INSTDIR"
  File /r "payload\*.*"

  ; The folder is created explicitly: a silent install has no UI to fall back on, and a shortcut
  ; into a folder that does not exist is the failure mode that leaves no message behind.
  CreateDirectory "$SMPROGRAMS\Clavo"
  CreateShortcut "$SMPROGRAMS\Clavo\Clavo.lnk" "$INSTDIR\Clavo.exe" \
    '--engine "$INSTDIR\AutoHotkey64.exe" --engine-args "PromptPocket.ahk --headless --data $APPDATA\PromptPocket"' \
    "$INSTDIR\Clavo.exe" 0
  CreateShortcut "$SMPROGRAMS\Clavo\Uninstall Clavo.lnk" "$INSTDIR\Uninstall.exe"

  WriteUninstaller "$INSTDIR\Uninstall.exe"
  WriteRegStr HKCU "Software\Clavo" "InstallDir" "$INSTDIR"
  WriteRegStr HKCU "${UNKEY}" "DisplayName" "${APPNAME}"
  WriteRegStr HKCU "${UNKEY}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKCU "${UNKEY}" "Publisher" "${PUBLISHER}"
  WriteRegStr HKCU "${UNKEY}" "DisplayIcon" "$INSTDIR\Clavo.exe"
  WriteRegStr HKCU "${UNKEY}" "UninstallString" "$INSTDIR\Uninstall.exe"
  WriteRegStr HKCU "${UNKEY}" "InstallLocation" "$INSTDIR"
  WriteRegDWORD HKCU "${UNKEY}" "NoModify" 1
  WriteRegDWORD HKCU "${UNKEY}" "NoRepair" 1
  ${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
  IntFmt $0 "0x%08X" $0
  WriteRegDWORD HKCU "${UNKEY}" "EstimatedSize" "$0"
SectionEnd

Section /o "Start Clavo when I sign in" SecAutostart
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "Clavo" \
    '"$INSTDIR\Clavo.exe" --engine "$INSTDIR\AutoHotkey64.exe" --engine-args "PromptPocket.ahk --headless --data $APPDATA\PromptPocket"'
SectionEnd

!insertmacro MUI_FUNCTION_DESCRIPTION_BEGIN
  !insertmacro MUI_DESCRIPTION_TEXT ${SecCore} "Clavo itself: the popup, the engine and the model layer."
  !insertmacro MUI_DESCRIPTION_TEXT ${SecAutostart} "Optional. One entry under your own Run key; untick it and nothing is added."
!insertmacro MUI_FUNCTION_DESCRIPTION_END

Section "Uninstall"
  ; The user's notes, settings and key stay: an uninstall is not a data loss.
  Delete "$SMPROGRAMS\Clavo\Clavo.lnk"
  Delete "$SMPROGRAMS\Clavo\Uninstall Clavo.lnk"
  Rmdir "$SMPROGRAMS\Clavo"
  DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "Clavo"
  DeleteRegKey HKCU "Software\Clavo"
  DeleteRegKey HKCU "${UNKEY}"
  RMDir /r "$INSTDIR"
SectionEnd
