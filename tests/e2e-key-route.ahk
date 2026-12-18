#Requires AutoHotkey v2.0
#SingleInstance Force
OnError(OnCrash)   ; no dialog in CI, and no exit code 0 for a run that died
; The key route, end to end, over real WinHttp: the user's own provider key, sent as a bearer
; header to an endpoint that checks it. Proved against a mock that enforces the key, so the
; request shape, the credential header, the provider's own error text and the rule that a failed
; call never eats the text are all shown without an account, a bill or a network.
;
; Three runs, one engine each:
;   A  the right key      -> the call goes out, comes back, and lands in the field
;   B  a wrong key        -> http 401 with the provider's own message, and the field is untouched
;   C  nothing listening  -> an error, and the field is untouched
;
; Usage: AutoHotkey64.exe e2e-key-route.ahk <path-to-AutoHotkey64.exe> [goodBase] [deadBase]
; Needs bench\mock-model-server.py --port 8101 --key <KEY> behind goodBase.
; Results in tests\e2e-key-route-results.txt. Exit code = failures.
#Include ..\src\Secret.ahk
SendLevel(1)
ahk := A_Args.Length ? A_Args[1] : A_AhkPath
goodBase := A_Args.Length >= 2 ? A_Args[2] : "http://127.0.0.1:8101/v1"
deadBase := A_Args.Length >= 3 ? A_Args[3] : "http://127.0.0.1:9/v1"
root := A_ScriptDir "\.."
key := "sk-clavo-test-8f2a-not-a-real-key"
original := "this are a test"

report := "", failed := 0, logf := ""
resPath := A_ScriptDir "\e2e-key-route-results.txt"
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
WaitLog(needle, ms := 8000, from := 0) {
    t := A_TickCount
    while A_TickCount - t < ms {
        jl := LogText()
        if StrLen(jl) > from && InStr(SubStr(jl, from + 1), needle)
            return true
        Sleep(50)
    }
    return false
}
; What the journal said after a point, whole. Assertions search this and nothing shorter: a
; message further down the slice is silently outside a capped one, which is how three checks
; failed a run while the journal held exactly the text they looked for.
LogSince(from) => SubStr(LogText(), from + 1)
; The same, flattened and short, for a failure bracket only. Never assert on this.
Since(from) => SubStr(StrReplace(LogSince(from), "`n", " | "), 1, 240)
ModsUp(ms := 1000) {
    ; The engine journals "paused" from inside the chord's own thread, so the chord's Ctrl and Alt
    ; can still be physically down when the next chord is synthesised - and then ^!r does not
    ; arrive as ^!r at all. The engine waits for the same thing (Win.WaitModifiersUp) before it
    ; sends its own keystrokes; the test needs the equivalent before it sends.
    t := A_TickCount
    while A_TickCount - t < ms {
        if !(GetKeyState("Ctrl", "P") || GetKeyState("Alt", "P") || GetKeyState("Shift", "P")
            || GetKeyState("LWin", "P") || GetKeyState("RWin", "P"))
            return true
        Sleep(10)
    }
    return false
}
NotepadText() {
    try return ControlGetText("Edit1", "ahk_exe notepad.exe")
    try return ControlGetText("RichEditD2DPT1", "ahk_exe notepad.exe")
    return ""
}
Field(n) {
    global logf
    out := "", pos := 1
    while RegExMatch(LogText(), '"' n '":(\d+)', &m, pos) {
        out := m[1]
        pos := m.Pos + m.Len
    }
    return out
}
SetField(t) {
    WinActivate("ahk_exe notepad.exe")
    Sleep(300)
    Send("^a")
    Sleep(150)
    Send("{Delete}")
    Sleep(150)
    Send(t)
    Sleep(300)
    Send("^a")
    Sleep(250)
}
KeySettings(dir, base) {
    return '{"logFile":"' StrReplace(dir "\events.log", "\", "\\") '","clipboardRestoreMs":400'
        . ',"modelRoute":"key","keyApi":"openai","keyBase":"' base '","keyModel":"gpt-clavo-test"'
        . ',"actionsEnabled":1,"actionRewrite":"^!r","actionUndo":"^!z","aiTimeoutMs":15000}'
}
; A fresh data folder, the key in the same DPAPI store the CLI writes, then the engine.
StartEngine(tag, base, storedKey) {
    global ahk, root, logf
    data := A_Temp "\pp-key-" tag
    try DirDelete(data, 1)
    DirCreate(data)
    FileCopy(root "\sample\e2e-notes.json", data "\notes.json")
    logf := data "\events.log"
    FileAppend(KeySettings(data, base), data "\settings.json", "UTF-8")
    stored := 0
    try stored := Secret.Set(data, storedKey)
    Run(Format('"{1}" "{2}\PromptPocket.ahk" --data "{3}" --nogui', ahk, root, data), , , &pid)
    return Map("data", data, "pid", pid, "stored", stored)
}
Kill(pid) {
    try ProcessClose(pid)
    Sleep(500)
}

; ---------- Notepad first: dismiss any restore/tip popup before the engine watches ----------
Run("notepad.exe")
WinWait("ahk_exe notepad.exe", , 10)
WinActivate("ahk_exe notepad.exe")
Sleep(1200)
Send("{Esc}")
Sleep(300)

; ---------- A. the right key ----------
eng := StartEngine("good", goodBase, key)
Check("A: the key is stored protected", eng["stored"] > 0 && FileExist(eng["data"] "\secrets.dat"), "secrets.dat " (FileExist(eng["data"] "\secrets.dat") ? "written" : "MISSING"))
Check("A: the engine starts", WaitLog('"event":"ready"', 10000))
SetField(original)
from := StrLen(LogText())
ModsUp()
Send("^!r")
okA := WaitLog('"event":"action","', 25000, from)
Check("A: the action completed over the key route", okA, okA ? "" : Since(from))
jl := LogSince(from)
Check("A: the journal says the key route asked", InStr(jl, '"route":"key"') && InStr(jl, '"api":"openai"'), Since(from))
ms := Field("modelMs")
Check("A: the model leg is timed", ms != "", "modelMs " ms)
Sleep(600)
txt := NotepadText()
Check("A: the field holds the model's reply", InStr(txt, "tracking number") > 0, txt)
Check("A: the key is not in the journal", !InStr(LogText(), key))
Kill(eng["pid"])

; ---------- B. a wrong key: the provider's own refusal, and the text survives it ----------
eng := StartEngine("bad", goodBase, key "-wrong")
Check("B: the engine starts", WaitLog('"event":"ready"', 10000))
SetField(original)
from := StrLen(LogText())
ModsUp()
Send("^!r")
okB := WaitLog('"event":"action-error"', 25000, from)
Check("B: a wrong key is reported, not swallowed", okB, okB ? "" : Since(from))
Check("B: the message carries the http status", InStr(LogSince(from), "http 401"), Since(from))
Check("B: the provider's own words are kept", InStr(LogSince(from), "invalid api key"), Since(from))
Sleep(600)
Check("B: nothing was pasted over the text", NotepadText() = original, NotepadText())
Check("B: the wrong key is not in the journal", !InStr(LogText(), key "-wrong"))
Kill(eng["pid"])

; ---------- C. nothing listening: an error, not a silent nothing ----------
eng := StartEngine("dead", deadBase, key)
Check("C: the engine starts", WaitLog('"event":"ready"', 10000))
SetField(original)
from := StrLen(LogText())
ModsUp()
Send("^!r")
okC := WaitLog('"event":"action-error"', 25000, from)
Check("C: a dead endpoint is reported", okC, okC ? "" : Since(from))
Check("C: the message is a sentence, not a hex code", InStr(LogSince(from), "nothing is listening on that address"), Since(from))
Sleep(600)
Check("C: nothing was pasted over the text", NotepadText() = original, NotepadText())
Kill(eng["pid"])

; Each check was written as it ran, so a run that dies still says how far it got.
FileAppend("failed=" failed "`n", resPath, "UTF-8")
try ProcessClose("notepad.exe")
ExitApp(failed)
