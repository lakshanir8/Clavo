#Requires AutoHotkey v2.0
#SingleInstance Force
OnError(OnCrash)   ; no dialog in CI, and no exit code 0 for a run that died
; Integration: real engine (plan A) + WebView2 shell popup (plan B), Notepad, injected keys.
; Usage: AutoHotkey64.exe tests\integration-ui.ahk <ahk.exe> <Clavo.exe>
; Results in tests\integration-results.txt. Exit code = failures.
SendLevel(1)
ahk := A_Args[1]
shell := A_Args[2]
root := A_ScriptDir "\.."
data := A_Temp "\pp-int"
try DirDelete(data, 1)
DirCreate(data)
FileCopy(root "\sample\e2e-notes.json", data "\notes.json")
logf := data "\events.log"
FileAppend('{"logFile":"' StrReplace(logf, "\", "\\") '","clipboardRestoreMs":400}', data "\settings.json", "UTF-8")

report := "", failed := 0
; Each check is written as it runs, not only in the summary at the end: this step once failed
; after 40 s against 15 s when green, and a results file written only at the end left nothing
; to read. OnError above would have swallowed the error too, so both are recorded.
resPath := A_ScriptDir "\..\tests\integration-results.txt"
if FileExist(resPath)
    try FileDelete(resPath)
OnCrash(e, mode) {
    global resPath
    try FileAppend("ERROR " e.Message " (" e.What " line " e.Line ")`n" e.Stack, resPath, "UTF-8")
    ExitApp(3)
}
Check(name, cond, extra := "") {
    global report, failed, resPath
    line := (cond ? "PASS " : "FAIL ") name (extra != "" ? "  [" extra "]" : "")
    report .= line "`n"
    if !cond
        failed++
    FileAppend(line "`n", resPath, "UTF-8")
}
LogText() {
    static last := ""
    loop 5 {
        try {
            last := FileExist(logf) ? FileRead(logf, "UTF-8") : ""
            return last
        }
        Sleep(20)
    }
    return last
}
WaitLog(needle, ms := 4000) {
    t := A_TickCount
    while A_TickCount - t < ms {
        if InStr(LogText(), needle)
            return true
        Sleep(50)
    }
    return false
}
NumField(line, key) {
    ; the leading quote keeps "x" from matching inside "caret_x"
    if RegExMatch(line, '"' key '":(-?\d+)', &m)
        return Integer(m[1])
    return ""
}
NotepadText() {
    try return ControlGetText("Edit1", "ahk_exe notepad.exe")
    try return ControlGetText("RichEditD2DPT1", "ahk_exe notepad.exe")
    return ""
}

shellLog := data "\shell-events.ndjson"
cmdline := '"' shell '" --log "' shellLog '" --engine "' ahk '" --engine-args "' root '\PromptPocket.ahk --headless --data ' data '"'
Run(cmdline, , , &shellPid)
Check("engine ready through shell", WaitLog('"event":"ready"', 15000))

Run("notepad.exe")
WinWait("ahk_exe notepad.exe", , 10)
WinActivate("ahk_exe notepad.exe")
WinMove(60, 60, 720, 420, "ahk_exe notepad.exe")
Sleep(600)

Send("depl")
Check("engine shows results", WaitLog('"event":"show"', 8000))
t0 := A_TickCount
while A_TickCount - t0 < 8000 && !(FileExist(shellLog) && InStr(FileRead(shellLog, "UTF-8"), '"event":"size"'))
    Sleep(100)
sl0 := FileExist(shellLog) ? FileRead(shellLog, "UTF-8") : ""
Check("popup UI reported size", InStr(sl0, '"event":"size"') > 0)
Sleep(3500)                       ; leave the popup up for the screen capture
Send("{Tab}")                     ; engine pastes the top match (Deploy command)
Sleep(900)
txt := NotepadText()
Check("tab pastes top match", InStr(txt, "npm run deploy") > 0, SubStr(txt, 1, 40))

Send("^a{Delete}")
Sleep(400)
Send("alp")                       ; second popup for the capture, then dismiss
Check("second results", WaitLog('Alpha', 6000))
Sleep(3500)
Send("{Esc}")
Check("esc hides popup", WaitLog('"event":"hide"', 4000))

; The engine flushes stdout in bursts, so results can land well after typing.
; By end of session the placement must have happened; check the final log.
Sleep(1500)
sl := FileExist(shellLog) ? FileRead(shellLog, "UTF-8") : ""
Check("shell placed popup from engine caret x,y", InStr(sl, '"event":"placed"') > 0 && !InStr(sl, '"caret_x":-1'))
Check("popup window visible when placed", InStr(sl, '"visible":true') > 0)
; The popup followed the caret. Assert what matters, and something that cannot race: every time
; the shell placed the window, its x,y were the caret x,y the engine sent, and the caret sat in at
; least two different places during the session - so "it followed" is not one lucky placement.
; This used to look for a "moved" event. The shell writes that only from a caret event, the engine
; sends a caret event only from a reposition 50 ms after a show, and that repositions only if the
; caret happened to move inside the window. It passed in run 69 and failed in run 76 while run 76's
; own shell-events.ndjson held five placements, each with x = caret_x and y = caret_y and no moved
; event at all.
placed := 0, offCaret := 0, noCaret := 0, seen := Map(), firstBad := ""
for line in StrSplit(sl, "`n") {
    if !InStr(line, '"event":"placed"')
        continue
    placed++
    x := NumField(line, "x"), y := NumField(line, "y")
    cx := NumField(line, "caret_x"), cy := NumField(line, "caret_y")
    if cx = "" || cx = -1 {
        noCaret++
        continue
    }
    seen[cx] := 1
    if x != cx || y != cy {
        offCaret++
        if firstBad = ""
            firstBad := "first mismatch: popup " x "," y " vs caret " cx "," cy
    }
}
Check("the popup was placed at the caret on every placement", placed > 0 && offCaret = 0 && noCaret = 0,
    "placements " placed ", off the caret " offCaret ", no caret " noCaret (firstBad != "" ? "; " firstBad : ""))
Check("the popup followed the caret across positions", seen.Count >= 2, "distinct caret x: " seen.Count)

try FileCopy(shellLog, root "\shell-events.ndjson", 1)
FileAppend("failed=" failed "`n", resPath, "UTF-8")
try ProcessClose("notepad.exe")
try ProcessClose(shellPid)
ExitApp(failed)
