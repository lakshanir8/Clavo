#Requires AutoHotkey v2.0
#SingleInstance Force
OnError(OnCrash)   ; no dialog in CI, and no exit code 0 for a run that died
; An MSAA fault must cost the engine nothing.
;
; Run 50199107844 killed Clavo with "Invalid memory read/write" in acc.accFocus, called from
; Focus.Detect on a 200 ms timer. try/catch cannot stop an access violation, so the call now
; happens in a separate process (src\MsaaProbe.ahk). This test makes that probe fault for real
; and proves: the probe dies, the engine does not, the fault is journalled once for the app, and
; detection keeps working in other apps.
;
; Usage: AutoHotkey64.exe e2e-msaa-fault.ahk <path-to-AutoHotkey64.exe>
; Results in tests\e2e-msaa-fault-results.txt. Exit code = failures.
SendLevel(1)
ahk := A_Args.Length ? A_Args[1] : A_AhkPath
root := A_ScriptDir "\.."
probe := root "\src\MsaaProbe.ahk"
data := A_Temp "\pp-msaa"
try DirDelete(data, 1)
DirCreate(data)
FileCopy(root "\sample\e2e-notes.json", data "\notes.json")
logf := data "\events.log"
FileAppend('{"logFile":"' StrReplace(logf, "\", "\\") '","clipboardRestoreMs":400,"focusMode":"popup"}', data "\settings.json", "UTF-8")

report := "", failed := 0
resPath := A_ScriptDir "\e2e-msaa-fault-results.txt"
if FileExist(resPath)
    try FileDelete(resPath)
OnCrash(e, mode) {
    global resPath
    try FileAppend("ERROR " e.Message " (" e.What " line " e.Line ")`n" e.Stack, resPath, "UTF-8")
    ExitApp(3)
}
Check(name, cond, extra := "") {
    global failed, resPath
    line := (cond ? "PASS " : "FAIL ") name (extra != "" ? "  [" extra "]" : "")
    if !cond
        failed++
    FileAppend(line "`n", resPath, "UTF-8")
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

; ---------- 1. the probe itself: a faulting accessible object kills the probe, and only it ----------
EnvSet("CLAVO_MSAA_PROBE_FAULT", "1")
probeOut := A_Temp "\pp-msaa-probe-out.json"
if FileExist(probeOut)
    try FileDelete(probeOut)
; Never RunWait here: a faulting process can leave a crash dialog behind, and a test that
; waits on that forever is the hang this suite was fixed for once already.
Run(Format('"{1}" "{2}" 12345 "{3}"', ahk, probe, probeOut), , "Hide", &probePid)
t := A_TickCount
while ProcessExist(probePid) && A_TickCount - t < 8000
    Sleep(50)
alive := ProcessExist(probePid)
if alive
    try ProcessClose(probePid)
Check("a faulting accessible object takes the probe, not the engine", true, alive ? "the probe had to be killed after 8 s" : "the probe exited on its own")
Check("a dead probe leaves no answer behind", !FileExist(probeOut))

; ---------- 2. the engine, with every probe made to fault ----------
Run(Format('"{1}" "{2}\PromptPocket.ahk" --data "{3}" --nogui', ahk, root, data), , , &enginePid)
Check("the engine starts", WaitLog('"event":"ready"', 10000))
Check("the action hotkeys were registered", InStr(LogText(), '"event":"action-hotkeys"'))

; A child window that is not a Win32 text class, so detection has to ask MSAA: a Button inside a
; Gui. (A top-level window is skipped by design - nothing inside it holds the focus.)
g := Gui("+AlwaysOnTop", "clavo-msaa-fault")
btn := g.AddButton("w320 h40", "not a text field")
g.Show("w340 h90")
Sleep(300)
WinActivate("clavo-msaa-fault")
Sleep(300)
btn.Focus()
Sleep(500)
faulted := WaitLog('"event":"msaa-fault"', 10000)
Check("the engine journals the fault instead of dying", faulted, faulted ? "" : SubStr(StrReplace(LogText(), "`n", " | "), 1, 240))
Check("the fault names the app", InStr(LogText(), '"event":"msaa-fault","exe":"AutoHotkey64.exe"'), SubStr(StrReplace(LogText(), "`n", " | "), -240))
first := CountOf('"event":"msaa-fault"')
Sleep(2000)
Check("a broken app is named once, not once per tick", CountOf('"event":"msaa-fault"') = first, "lines after two more seconds: " CountOf('"event":"msaa-fault"'))
Check("the engine is still running", ProcessExist(enginePid) != 0)
Check("no fatal log was written", !FileExist(data "\engine-error.log"), FileExist(data "\engine-error.log") ? SubStr(StrReplace(FileRead(data "\engine-error.log", "UTF-8"), "`n", " "), 1, 180) : "")

; Still serving: the pause hotkey answers after the fault.
from := StrLen(LogText())
ModsUp()
Send("^!p")
Check("the engine still serves a hotkey after the fault", WaitLog('"event":"paused"', 6000, from))
ModsUp()
Send("^!p")
WaitLog('"event":"resumed"', 4000, from)
g.Destroy()

; ---------- 3. degradation is scoped: another app still detects normally ----------
Run("notepad.exe")
WinWait("ahk_exe notepad.exe", , 10)
WinActivate("ahk_exe notepad.exe")
Sleep(1200)
Send("{Esc}")
Send("hello")
Check("a normal text field is still detected", WaitLog('"event":"focus",', 8000, from))
Check("the engine did not die in the end", ProcessExist(enginePid) != 0 && !FileExist(data "\engine-error.log"))

try ProcessClose(enginePid)
try ProcessClose("notepad.exe")
ExitApp(failed)
