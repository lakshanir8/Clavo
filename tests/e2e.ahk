#Requires AutoHotkey v2.0
#SingleInstance Force
OnError(OnCrash)   ; no dialog in CI, and no exit code 0 for a run that died
; End-to-end on a real Windows desktop: Notepad + the real engine + real injected keystrokes.
; Usage: AutoHotkey64.exe e2e.ahk <path-to-AutoHotkey64.exe>
; Results in tests\e2e-results.txt. Exit code = failures.

; AHK-generated input (level 0) cannot trigger other hook hotkeys; level 1 behaves like a real keyboard for them.
SendLevel(1)
ahk := A_Args.Length ? A_Args[1] : A_AhkPath
root := A_ScriptDir "\.."
data := A_Temp "\pp-e2e"
try DirDelete(data, 1)
DirCreate(data)
FileCopy(root "\sample\e2e-notes.json", data "\notes.json")
logf := data "\events.log"
FileAppend('{"logFile":"' StrReplace(logf, "\", "\\") '","clipboardRestoreMs":400,"theme":"dark"}', data "\settings.json", "UTF-8")

report := "", failed := 0
; Each check is written out as it runs, not only in the summary at the end: this script runs a
; real desktop for two minutes, and a run that dies half way used to leave nothing behind, so
; a failed CI step said only that it failed. OnError above swallows errors, which made that
; worse: the script carried on after an exception with no record of where it happened.
resPath := A_ScriptDir "\e2e-results.txt"
if FileExist(resPath)
    try FileDelete(resPath)
; An unhandled error ends the thread, and the process then exits 0, which reads as a pass: on a
; CI runner this script wrote one check and exited 0 because its stdout write threw. Record the
; error where the artifact can see it and fail the step instead.
OnCrash(e, mode) {
    global resPath
    try FileAppend("ERROR " e.Message " (" e.What " line " e.Line ")`n" e.Stack, resPath, "UTF-8")
    ExitApp(3)
}
Check(name, cond, extra := "") {
    global report, failed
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
; Same, but only text written after a point in the log, so a second pause/resume cycle cannot be
; satisfied by the first one's line.
WaitLogAfter(needle, from, ms := 4000) {
    t := A_TickCount
    while A_TickCount - t < ms {
        log := LogText()
        if StrLen(log) > from && InStr(SubStr(log, from + 1), needle)
            return true
        Sleep(50)
    }
    return false
}
NotepadText() {
    try return ControlGetText("Edit1", "ahk_exe notepad.exe")
    try return ControlGetText("RichEditD2DPT1", "ahk_exe notepad.exe")
    return ""
}
Clear() {
    Send("^a{Delete}")
    Sleep(200)
}

FollowsCaret(ms := 4000) {
    ; What the engine owns: the popup x equals the caret x it read, and that caret came from
    ; the OS caret API, not from the focus/mouse fallback. Notepad's reported caret x only
    ; advances in coarse steps (measured: it held the line start for a whole word in two
    ; runs), so how far Notepad moved its caret is not something this test can assert.
    ; The log is key-sorted: caretSrc, caretX, caretY, ... popX.
    t := A_TickCount
    while A_TickCount - t < ms {
        log := LogText()
        last := ""
        pos := 1
        while RegExMatch(log, '"caretSrc":"([a-z]+)"[^\n]*?"caretX":(\d+),"caretY":\d+[^\n]*?"popX":(\d+)', &m, pos) {
            last := m, pos := m.Pos + m.Len
        }
        if IsObject(last) && (last[1] = "gti" || last[1] = "caretgetpos") && last[2] = last[3] && last[2] >= CaretBase()
            return true
        Sleep(50)
    }
    return false
}
CaretBase() {
    ; The caret x a line starts at differs per machine (8 here, 38 on the CI runner), so the
    ; baseline is the first caret x this run's log recorded, not a constant.
    if RegExMatch(LogText(), '"caretX":(\d+)', &m)
        return Integer(m[1])
    return 0
}
CaretReport() {
    ; last caret/pop pair and where the caret came from, so a red run says why
    log := LogText(), out := "", pos := 1
    while RegExMatch(log, '"caretSrc":"([a-z]+)"[^\n]*?"caretX":(\d+),"caretY":(\d+)[^\n]*?"popX":(\d+)', &m, pos) {
        out := "src " m[1] " caret " m[2] "," m[3] " pop " m[4], pos := m.Pos + m.Len
    }
    return out = "" ? "no caret/pop pair in the log" : out
}
Run(Format('"{1}" "{2}\PromptPocket.ahk" --data "{3}" --nogui', ahk, root, data), , , &enginePid)
Check("engine starts", WaitLog('"event":"ready"', 8000))
Run("notepad.exe")
WinWait("ahk_exe notepad.exe", , 10)
WinActivate("ahk_exe notepad.exe")
Sleep(1500)
Send("{Esc}")        ; close any Windows 11 notepad restore/tip popup
Sleep(300)

; 1. as-you-type popup, match anywhere, case-insensitive
Send("DEPL")
Check("popup shows for 'DEPL' (match anywhere, any case)", WaitLog('"top":"deploy"'))
Check("popup x tracks the caret the engine read (OS caret, not the mouse)", FollowsCaret(), CaretReport())
Sleep(2500)   ; hold so the screen recording shows Notepad text and popup together
Check("popup does not cover the caret line", InStr(LogText(), '"popH"') && !InStr(LogText(), '"overlap":1'), RegExMatch(LogText(), '"caretX":(\d+),"caretY":(\d+)', &cm) ? "caret " cm[1] "," cm[2] : "no caret")
; 2. Tab pastes and replaces typed text
Send("{Tab}")
Check("paste event logged", WaitLog('"event":"paste","id":"deploy"'))
Sleep(500)
txt := NotepadText()
Check("Notepad holds pasted text only (typed 'DEPL' removed)", txt = "npm run deploy -- --prod", txt)

; 3. clipboard restored
A_Clipboard := "KEEPME"
Clear()
Send("reach")
WaitLog('"top":"thanks"')
Send("{Tab}")
Sleep(1200)
Check("clipboard restored after paste", A_Clipboard = "KEEPME", A_Clipboard)
Check("second paste landed", InStr(NotepadText(), "I will reply soon"))

; 4. arrows choose another result
Clear()
Send("alpha")
WaitLog('"top":"alpha"')
Send("{Down}")
Check("Down selects second", WaitLog('"event":"select"') && InStr(LogText(), '"selected":2'))
Send("{Tab}")
Sleep(600)
Check("second choice pasted", InStr(NotepadText(), "alpha first note") || InStr(NotepadText(), "alpha second note"), NotepadText())

; 5. Esc closes, keeps typed text
Clear()
Send("depl")
WaitLog('"top":"deploy"')
Send("{Esc}")
Check("Esc logs dismiss", WaitLog('"event":"dismiss"'))
Sleep(300)
Check("Esc did not paste", NotepadText() = "depl", NotepadText())

; 6. pause hotkey stops suggestions, and the same chord gets you out again. Twice: one cycle
; cannot tell a dropped press from a working one, and a pause with no route back is the trap
; this test exists for.
loop 2 {
    Clear()
    from := StrLen(LogText())
    Send("^!p")
    Check("pause logged", WaitLogAfter('"event":"paused"', from))
    before := StrLen(LogText())
    Send("deploy")
    Sleep(800)
    Check("no popup while paused", !InStr(SubStr(LogText(), before), '"event":"show"'))
    from := StrLen(LogText())
    Send("^!p")
    Check("resume logged", WaitLogAfter('"event":"resumed"', from))
}

; 7. no match -> no popup
Clear()
before := StrLen(LogText())
Send("qqqzzz")
Sleep(800)
Check("no popup for no match", !InStr(SubStr(LogText(), before), '"event":"show"'))

try ProcessClose(enginePid)
; --- headless stdout: every keystroke's event must be on stdout immediately (no one-keystroke lag)
try ProcessClose(enginePid)
Sleep(500)
hdata := A_Temp "\pp-e2e-headless"
try DirDelete(hdata, 1)
DirCreate(hdata)
FileCopy(root "\sample\e2e-notes.json", hdata "\notes.json")
FileAppend('{"focusMode":"off"}', hdata "\settings.json", "UTF-8")   ; one results event per keystroke: no browse event on focus
hout := hdata "\stdout.log"
Run(Format('{1} /c ""{2}" "{3}\PromptPocket.ahk" --data "{4}" --headless --nogui > "{5}""', A_ComSpec, ahk, root, hdata, hout), , "Hide", &hpid)
t0 := A_TickCount
while A_TickCount - t0 < 8000 && !(FileExist(hout) && InStr(HeadlessOut(hout), '"event":"ready"'))
    Sleep(50)
HeadlessOut(f) {
    try return FileRead(f, "UTF-8")
    return ""
}
WinActivate("ahk_exe notepad.exe")
Sleep(500)
Clear()
Send("alp")
t0 := A_TickCount
ok := false
while A_TickCount - t0 < 1500 {
    o := HeadlessOut(hout)
    if InStr(o, '"event":"results"') && InStr(o, '"query":"alp"') {
        ok := true
        break
    }
    Sleep(30)
}
Check("headless stdout has results for the LAST keystroke ('alp') within 1.5 s", ok, ok ? "after " (A_TickCount - t0) " ms" : SubStr(HeadlessOut(hout), -300))
Check("headless: one results event per keystroke (al, alp)", StrSplit(HeadlessOut(hout), '"event":"results"').Length - 1 = 2, StrSplit(HeadlessOut(hout), '"event":"results"').Length - 1)
try RunWait("taskkill /F /T /PID " hpid, , "Hide")
FileAppend("failed=" failed "`n", resPath, "UTF-8")
try ProcessClose("notepad.exe")
try ProcessClose(enginePid)
ExitApp(failed)
