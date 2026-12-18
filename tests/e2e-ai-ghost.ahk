#Requires AutoHotkey v2.0
#SingleInstance Force
OnError(OnCrash)   ; no dialog in CI, and no exit code 0 for a run that died
; AI-ghost e2e on a real desktop: ghost focus mode with ghostSource "ai" asks a local
; llama.cpp server for a continuation, shows it as an inline ghost, Tab accepts it.
; Password fields must never trigger a request. Needs llama-server on PP_AI_ENDPOINT.
; Usage: AutoHotkey64.exe e2e-ai-ghost.ahk <path-to-AutoHotkey64.exe>
; Results in tests\e2e-ai-ghost-results.txt. Exit code = failures.
SendLevel(1)
ahk := A_Args.Length ? A_Args[1] : A_AhkPath
root := A_ScriptDir "\.."
endpoint := EnvGet("PP_AI_ENDPOINT") != "" ? EnvGet("PP_AI_ENDPOINT") : "http://127.0.0.1:8089"

report := "", failed := 0
; An unhandled error ends the thread and the process then exits 0, which reads as a pass.
OnCrash(e, mode) {
    try FileAppend("ERROR " e.Message " (" e.What " line " e.Line ")`n" e.Stack, A_ScriptDir "\e2e-ai-ghost-results.txt", "UTF-8")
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

; ---------- A. ghostSource "ai": typed text -> local-model ghost -> Tab accepts ----------
AiSettings(dir) {
    global endpoint
    return '{"logFile":"' StrReplace(dir "\events.log", "\", "\\")
        . '","clipboardRestoreMs":400,"focusMode":"ghost","ghostSource":"ai","aiEndpoint":"' endpoint
        . '","aiDebounceMs":400,"aiMaxWords":10,"aiTimeoutMs":30000}'
}
pidA := StartEngine(A_Temp "\pp-ai-a", AiSettings(A_Temp "\pp-ai-a"))
Check("A: engine starts", WaitLog('"event":"ready"', 8000))
Diag(tag) {
    global logf, pidA
    errf := StrReplace(logf, "events.log", "engine-error.log")
    err := FileExist(errf) ? FileRead(errf, "UTF-8") : ""
    alive := ProcessExist(pidA) ? "alive" : "DEAD"
    return tag ": engine " alive (err != "" ? "; engine-error.log: " StrReplace(err, "`n", " | ") : "")
}
WinActivate("ahk_exe notepad.exe")
Check("A: text field focus detected", WaitLog('"event":"focus",'))
Check("A: field context captured", WaitLog('"event":"ai-context"'))
Send("The meeting has been moved to")
t0 := A_TickCount
Check("A: model asked after the typing pause", WaitLog('"event":"ai-request"', 10000))
got := WaitLog('"event":"ai-ghost"', 45000)
k2g := A_TickCount - t0
Check("A: AI ghost arrived", got, "keystroke-to-ghost " k2g " ms; " Diag("A"))
ms := 0, len := 0, tps := 0
; Field order in the event JSON is not fixed; parse each field on the ai-ghost line.
for line in StrSplit(LogText(), "`n") {
    if !InStr(line, '"event":"ai-ghost"')
        continue
    if RegExMatch(line, '"ms":(\d+)', &mm)
        ms := Integer(mm[1])
    if RegExMatch(line, '"tps":"?([\d.]+)"?', &mt)
        tps := mt[1]
    if RegExMatch(line, '"len":(\d+)', &ml)
        len := Integer(ml[1])
}
Check("A: completion latency measured", got && ms > 0, "request-to-ghost " ms " ms, " tps " tok/s server-side")
Check("A: ghost text non-empty", got && len > 0, "ghost " len " chars")
Send("{Tab}")
accepted := WaitLog('"event":"paste","id":"ai"', 5000)
Check("A: Tab accepts the AI ghost", accepted)
Sleep(600)
txt := NotepadText()
Check("A: Notepad holds typed text plus the continuation",
    accepted && SubStr(txt, 1, 29) = "The meeting has been moved to" && StrLen(txt) > 30, SubStr(txt, 1, 80))
Send("^a{Delete}")
Sleep(300)
Kill(pidA)

; ---------- B. password field: never asked, never completed ----------
pidB := StartEngine(A_Temp "\pp-ai-b", AiSettings(A_Temp "\pp-ai-b"))
Check("B: engine starts", WaitLog('"event":"ready"', 8000))
cReq := CountOf('"event":"ai-request"')
cPw := CountOf('"reason":"password"')
g := Gui(, "AiPasswordTest")
e1 := g.AddEdit("w320 Password")
g.Show("x700 y120")
WinActivate("AiPasswordTest")
Sleep(600)
e1.Focus()
Sleep(400)
Send("supersecret1")
Sleep(3000)
Check("B: password field skipped", CountOf('"reason":"password"') > cPw)
Check("B: no model request from a password field", CountOf('"event":"ai-request"') = cReq)
Check("B: no AI ghost on a password field", CountOf('"event":"ai-ghost"') = 0)
g.Destroy()
Kill(pidB)

FileAppend("failed=" failed "`n" report, A_ScriptDir "\e2e-ai-ghost-results.txt", "UTF-8")
try ProcessClose("notepad.exe")
ExitApp(failed)
