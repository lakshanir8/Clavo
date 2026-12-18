#Requires AutoHotkey v2.0
#SingleInstance Force
OnError(OnCrash)   ; no dialog in CI, and no exit code 0 for a run that died
; Focus-detection e2e on a real desktop: typing/search bar -> popup (browse) or inline
; ghost, chosen by settings focusMode. Password and read-only fields stay excluded.
; Usage: AutoHotkey64.exe e2e-focus.ahk <path-to-AutoHotkey64.exe>
; Results in tests\e2e-focus-results.txt. Exit code = failures.
SendLevel(1)
ahk := A_Args.Length ? A_Args[1] : A_AhkPath
root := A_ScriptDir "\.."

report := "", failed := 0
; An unhandled error ends the thread and the process then exits 0, which reads as a pass.
OnCrash(e, mode) {
    try FileAppend("ERROR " e.Message " (" e.What " line " e.Line ")`n" e.Stack, A_ScriptDir "\e2e-focus-results.txt", "UTF-8")
    ExitApp(3)
}
Check(name, cond, extra := "") {
    global report, failed
    report .= (cond ? "PASS " : "FAIL ") name (extra != "" ? "  [" extra "]" : "") "`n"
    if !cond
        failed++
}
logf := ""
LogText() {
    global logf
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
CountOf(needle) => StrSplit(LogText(), needle).Length - 1
WaitLog(needle, ms := 5000) {
    t := A_TickCount
    while A_TickCount - t < ms {
        if InStr(LogText(), needle)
            return true
        Sleep(50)
    }
    return false
}
WaitMore(needle, base, ms := 5000) {
    t := A_TickCount
    while A_TickCount - t < ms {
        if CountOf(needle) > base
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
StartEngine(data, settings) {
    global logf
    try DirDelete(data, 1)
    DirCreate(data)
    FileCopy(root "\sample\e2e-notes.json", data "\notes.json")
    logf := data "\events.log"
    FileAppend(settings, data "\settings.json", "UTF-8")
    Run(Format('"{1}" "{2}\PromptPocket.ahk" --data "{3}" --nogui', ahk, root, data), , , &pid)
    return pid
}
Kill(pid) {
    try ProcessClose(pid)
    Sleep(500)
}

; ---------- Notepad first: dismiss any restore/tip popup before the engine watches ----------
Run("notepad.exe")
WinWait("ahk_exe notepad.exe", , 10)
WinActivate("ahk_exe notepad.exe")
Sleep(1500)
Send("{Esc}")
Sleep(300)

; ---------- A. focusMode "popup": focusing Notepad loads top notes, Tab pastes ----------
pidA := StartEngine(A_Temp "\pp-foc-a", '{"logFile":"' StrReplace(A_Temp "\pp-foc-a\events.log", "\", "\\") '","clipboardRestoreMs":400,"focusMode":"popup"}')
Check("A: engine starts", WaitLog('"event":"ready"', 8000))
WinActivate("ahk_exe notepad.exe")
Check("A: text field focus detected", WaitLog('"event":"focus",'))
Check("A: popup loaded with top notes before typing", WaitLog('"browse":1'))
Check("A: top note shown", WaitLog('"top":"deploy"'))
Send("{Tab}")
Check("A: Tab pastes top note, nothing typed to erase", WaitLog('"event":"paste","id":"deploy"') && WaitLog('"erased":0'))
Sleep(500)
Check("A: Notepad holds the pasted note", NotepadText() = "npm run deploy -- --prod", NotepadText())

; ---------- B. field classification: password and read-only skipped ----------
g := Gui(, "FocusTest")
e1 := g.AddEdit("w320", "plain field")
e2 := g.AddEdit("w320 Password")
e3 := g.AddEdit("w320 ReadOnly", "read only")
g.Show("x700 y120")
WinActivate("FocusTest")
Sleep(600)
cFocus := CountOf('"event":"focus",'), cBrowse := CountOf('"browse":1')
cPw := CountOf('"reason":"password"'), cRo := CountOf('"reason":"readonly"')
e2.Focus()
Check("B: password field skipped", WaitMore('"reason":"password"', cPw, 4000))
Sleep(400)
Check("B: no popup on a password field", CountOf('"browse":1') = cBrowse)
e1.Focus()
Check("B: plain edit field detected", WaitMore('"event":"focus","', cFocus))
Check("B: plain field loads the popup", WaitMore('"browse":1', cBrowse))
cBrowse2 := CountOf('"browse":1')
e3.Focus()
Check("B: read-only field skipped", WaitMore('"reason":"readonly"', cRo, 4000))
Sleep(400)
Check("B: no popup on a read-only field", CountOf('"browse":1') = cBrowse2)
g.Destroy()
Kill(pidA)

; ---------- C. focusMode "ghost": inline suggestion, completes the typed prefix ----------
pidC := StartEngine(A_Temp "\pp-foc-c", '{"logFile":"' StrReplace(A_Temp "\pp-foc-c\events.log", "\", "\\") '","clipboardRestoreMs":400,"focusMode":"ghost"}')
Check("C: engine starts", WaitLog('"event":"ready"', 8000))
WinActivate("ahk_exe notepad.exe")
Check("C: text field focus detected", WaitLog('"event":"focus",'))
Check("C: ghost shows the top note before typing", WaitLog('"ghost":"npm run deploy -- --prod"'))
Send("^a{Delete}")   ; clear the part-A paste
Sleep(300)
Send("np")
Check("C: ghost completes the typed prefix", WaitLog('"ghost":"m run deploy -- --prod"'))
Send("{Tab}")
Check("C: Tab accepts the ghost", WaitLog('"event":"paste","id":"deploy"') && WaitLog('"erased":2'))
Sleep(500)
Check("C: Notepad holds the completed note", NotepadText() = "npm run deploy -- --prod", NotepadText())
Kill(pidC)

; ---------- D. focusMode "off": detection silent ----------
pidD := StartEngine(A_Temp "\pp-foc-d", '{"logFile":"' StrReplace(A_Temp "\pp-foc-d\events.log", "\", "\\") '","focusMode":"off"}')
Check("D: engine starts", WaitLog('"event":"ready"', 8000))
g2 := Gui(, "FocusTest2")
e4 := g2.AddEdit("w320", "plain")
g2.Show("x700 y120")
WinActivate("FocusTest2")
e4.Focus()
Sleep(1000)
WinActivate("ahk_exe notepad.exe")
Sleep(1000)
Check("D: no focus events when off", CountOf('"event":"focus",') = 0 && CountOf('"browse":1') = 0, SubStr(LogText(), 1, 160))
g2.Destroy()
Kill(pidD)

FileAppend("failed=" failed "`n" report, A_ScriptDir "\e2e-focus-results.txt", "UTF-8")
try ProcessClose("notepad.exe")
ExitApp(failed)
