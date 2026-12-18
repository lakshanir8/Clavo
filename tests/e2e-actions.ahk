#Requires AutoHotkey v2.0
#SingleInstance Force
OnError(OnCrash)   ; no dialog in CI, and no exit code 0 for a run that died
; In-place actions, end to end, on a real desktop: a real edit control, the real hotkey, a real
; HTTP call over loopback and the paste back into the same field. Only the model is a mock.
;
; This is the feature the demo exists for and it had never been run outside unit tests, so every
; step is checked separately: the selection is read, the model is asked, the field is replaced,
; the latency is recorded, the pause gate refuses, and undo puts the original text back.
;
; Usage: AutoHotkey64.exe e2e-actions.ahk <path-to-AutoHotkey64.exe> [endpoint]
; Needs bench\mock-model-server.py listening on the endpoint (default http://127.0.0.1:8099).
; Results in tests\e2e-actions-results.txt. Exit code = failures.
SendLevel(1)
ahk := A_Args.Length ? A_Args[1] : A_AhkPath
endpoint := A_Args.Length >= 2 ? A_Args[2] : "http://127.0.0.1:8099"
root := A_ScriptDir "\.."
data := A_Temp "\pp-act"
try DirDelete(data, 1)
DirCreate(data)
FileCopy(root "\sample\e2e-notes.json", data "\notes.json")
logf := data "\events.log"
settings := '{"logFile":"' StrReplace(logf, "\", "\\") '","clipboardRestoreMs":400'
    . ',"modelRoute":"local","aiEndpoint":"' endpoint '","localModel":"mock"'
    . ',"actionsEnabled":1,"actionRewrite":"^!r","actionUndo":"^!z"}'
FileAppend(settings, data "\settings.json", "UTF-8")

report := "", failed := 0
resPath := A_ScriptDir "\e2e-actions-results.txt"
if FileExist(resPath)
    try FileDelete(resPath)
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
    ; last "name":value for a numeric field in the journal, so a run reports its own latency
    global logf
    out := ""
    pos := 1
    while RegExMatch(LogText(), '"' n '":(\d+)', &m, pos) {
        out := m[1]
        pos := m.Pos + m.Len
    }
    return out
}

original := "this are a test"
Run(Format('"{1}" "{2}\PromptPocket.ahk" --data "{3}" --nogui', ahk, root, data), , , &enginePid)
Check("engine starts", WaitLog('"event":"ready"', 10000))
Run("notepad.exe")
WinWait("ahk_exe notepad.exe", , 10)
WinActivate("ahk_exe notepad.exe")
Sleep(1200)
Send("{Esc}")        ; close any Windows 11 notepad restore/tip popup
Sleep(300)

; 1. rewrite the selection: type, select all, press the hotkey
Send(original)
Send("^a")
Sleep(200)
from := StrLen(LogText())
ModsUp()
Send("^!r")
answered := WaitLog('"event":"action","', 20000, from)
Check("the hotkey is answered", answered)
; When nothing happened, say which of the three it was: never registered, registered and never
; delivered, or delivered and refused before journalling. A test that fails without naming which
; is a test that costs a run to read.
Check("the action hotkeys were registered", InStr(LogText(), '"event":"action-hotkeys"') && InStr(LogText(), '^!r') && InStr(LogText(), '^!z'), "see the action-hotkeys line in the journal")
errPath := data "\engine-error.log"
Check("the engine did not die", !FileExist(errPath), FileExist(errPath) ? SubStr(StrReplace(FileRead(errPath, "UTF-8"), "`n", " "), 1, 180) : "")
if !answered {
    from2 := StrLen(LogText())
    ModsUp()
    Send("^!p")
    control := WaitLog('"event":"paused"', 6000, from2)
    Check("a control hotkey still reaches the engine", control, control ? "the pause chord worked, so delivery works and the action hotkey is the problem" : "no synthetic hotkey reached the engine in this session")
    if control {
        ModsUp()
        Send("^!p")
        WaitLog('"event":"resumed"', 4000)
    }
    Check("the journal says why nothing happened", InStr(SubStr(LogText(), from + 1), '"event":"action-refused"') || InStr(SubStr(LogText(), from + 1), '"event":"error"'))
}
jl := SubStr(LogText(), from + 1)
Check("the selection was read, not the whole field", InStr(jl, '"src":"selection"'))
Check("the model was asked over the local route", InStr(jl, '"route":"local"') && InStr(jl, '"api":"llamacpp"'))
Check("the action reports success", InStr(jl, '"ok":1'))
ms := Field("ms")
Check("the whole action is timed", ms != "" && Integer(ms) > 0, "ms " ms)
Check("the model leg is timed", Field("modelMs") != "", "modelMs " Field("modelMs"))
Sleep(600)
txt := NotepadText()
Check("the field holds the rewritten text", InStr(txt, "tracking number") > 0, txt)
Check("the typed original is gone from the field", !InStr(txt, original), txt)

; 2. undo puts the original back
from := StrLen(LogText())
ModsUp()
Send("^!z")
Check("undo is journalled", WaitLog('"event":"undo"', 8000, from))
Check("undo reports it ran", InStr(SubStr(LogText(), from + 1), '"ok":1'))
Sleep(600)
back := NotepadText()
Check("undo put the original text back", back = original, back)

; 3. the trust gates: a password field and a read-only field are refused, never read
pw := Gui("+AlwaysOnTop", "clavo-actions-password")
pwEdit := pw.AddEdit("w300 Password", "")
pw.Show("w320 h90")
Sleep(400)
pwEdit.Focus()
Sleep(400)
from := StrLen(LogText())
ModsUp()
Send("^!r")
Check("a password field is refused", WaitLog('"event":"action-refused"', 8000, from))
Check("the refusal names the password", InStr(SubStr(LogText(), from + 1), '"reason":"password"'))
pw.Destroy()

ro := Gui("+AlwaysOnTop", "clavo-actions-readonly")
roEdit := ro.AddEdit("w300 ReadOnly", "read only text")
ro.Show("w320 h90")
Sleep(400)
roEdit.Focus()
Sleep(400)
from := StrLen(LogText())
ModsUp()
Send("^!r")
refused := WaitLog('"event":"action-refused"', 8000, from)
; Which of the two it was when nothing is refused: the press never reached the engine, or it
; arrived and no gate said why. The engine now journals the press before every gate, so the log
; answers it instead of costing another run.
pressed := InStr(SubStr(LogText(), from + 1), '"event":"action-press"')
Check("a read-only field is refused", refused,
    refused ? "" : (pressed ? "the press arrived and no gate journalled a refusal" : "the press never reached the engine"))
Check("the refusal names read-only", InStr(SubStr(LogText(), from + 1), '"reason":"readonly"'), SubStr(StrReplace(SubStr(LogText(), from + 1), "`n", " | "), 1, 200))
ro.Destroy()

; 4. the pause gate refuses instead of acting
; Every wait here is scoped to a position taken before the key is sent. An unscoped wait finds
; the "paused" this test's own earlier fallback wrote, returns at once, and presses into a race -
; which is how this check failed a run while the engine was fine.
WinActivate("ahk_exe notepad.exe")   ; the pause hotkey is pressed while working, not on the popup
Sleep(300)
from := StrLen(LogText())
ModsUp()
Send("^!p")
pausedLine := WaitLog('"event":"paused"', 8000, from)
from := StrLen(LogText())
ModsUp()
Send("^!r")
refused := WaitLog('"event":"action-refused"', 6000, from)
refusedPaused := refused && InStr(SubStr(LogText(), from + 1), '"reason":"paused"')
; Two channels for one fact. A journal line can be lost between the engine writing it and this test
; reading the file, and a lost "paused" once read as a silent engine; a refusal that names paused
; is the engine itself saying it is paused, so either one is proof and the extra says which.
Check("the engine paused", pausedLine || refusedPaused,
    pausedLine ? "paused line in the journal" : (refusedPaused ? "no paused line; the refusal line names paused" : "no paused line and no refusal either"))
Check("a paused engine refuses the action", refused)
Check("the refusal names the reason", refusedPaused)
if !refused {
    ; A paused engine is meant to refuse, never to go quiet. When it does go quiet, say which of
    ; the two it was: the engine died, or it stopped hearing chords. Resume and press the same
    ; chord once more to tell them apart.
    Check("the engine was still running while paused", ProcessExist(enginePid) != 0)
    fromR := StrLen(LogText())
    ModsUp()
    Send("^!p")
    resumed := WaitLog('"event":"resumed"', 4000, fromR)
    fromP := StrLen(LogText())
    ModsUp()
    Send("^!r")
    heard := WaitLog('"event":"action-press"', 4000, fromP)
    Check("the engine hears a chord again after the pause", resumed && heard,
        "resumed " (resumed ? "yes" : "no") ", press heard " (heard ? "yes" : "no"))
} else {
    from := StrLen(LogText())
    ModsUp()
    Send("^!p")
    WaitLog('"event":"resumed"', 4000, from)
}

; A crash after the early "engine did not die" check was invisible: the journal just stopped.
errLate := data "\engine-error.log"
Check("the engine did not die by the end", !FileExist(errLate),
    FileExist(errLate) ? SubStr(StrReplace(FileRead(errLate, "UTF-8"), "`n", " "), 1, 200) : "")
try ProcessClose(enginePid)
FileAppend("failed=" failed "`n", resPath, "UTF-8")
try ProcessClose("notepad.exe")
ExitApp(failed)
