#Requires AutoHotkey v2.0
#SingleInstance Force
OnError(OnCrash)   ; no dialog in CI, and no exit code 0 for a run that died
; The popup follows a caret the app moves after the show - engine only, no shell and no WebView2,
; so this can run before the actions e2e step and cannot be blocked behind it.
;
; The caret is moved in a plain Win32 Edit of our own by posting the key straight to the control:
; the engine's hotkeys never see it (which is the point - this is a caret the app moved, not one of
; ours), and a posted key needs no focus and cannot block on another thread. The move is proved
; with EM_GETSEL before the follow is waited for, so a run that never moved the caret says that
; rather than printing an empty arrow.
;
; Usage: AutoHotkey64.exe e2e-caret-follow.ahk <path-to-AutoHotkey64.exe>
; Results in tests\e2e-caret-follow-results.txt. Exit code = failures.
SendLevel(1)
ahk := A_Args.Length ? A_Args[1] : A_AhkPath
root := A_ScriptDir "\.."
data := A_Temp "\pp-follow-e2e"
try DirDelete(data, 1)
DirCreate(data)
FileCopy(root "\sample\e2e-notes.json", data "\notes.json")
logf := data "\events.log"
FileAppend('{"logFile":"' StrReplace(logf, "\", "\\") '","clipboardRestoreMs":400}', data "\settings.json", "UTF-8")

report := "", failed := 0
resPath := A_ScriptDir "\e2e-caret-follow-results.txt"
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
LogText() {
    global logf
    try return FileExist(logf) ? FileRead(logf, "UTF-8") : ""
    return ""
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
; The last render stage the presenter announced, so a run that stops inside the presenter says where
; instead of just going quiet.
LastStage() {
    out := ""
    for line in StrSplit(LogText(), "`n")
        if InStr(line, '"event":"presenter-trace"')
            out := line
    return out = "" ? "no presenter-trace line" : out
}
LastStr(s, key) {
    out := "", pos := 1
    while RegExMatch(s, '"' key '":"([^"]*)"', &m, pos) {
        out := m[1]
        pos := m.Pos + m.Len
    }
    return out
}
LastInt(s, key) {
    out := "", pos := 1
    while RegExMatch(s, '"' key '":(-?\d+)', &m, pos) {
        out := m[1]
        pos := m.Pos + m.Len
    }
    return out
}

; The presenter's stages are traced into the journal: a presenter call that never returns takes the
; whole engine with it, and then the last stage announced is the only thing that says where it
; stopped.
EnvSet("CLAVO_TRACE_PRESENTER", "1")
Run(Format('"{1}" "{2}\PromptPocket.ahk" --data "{3}" --nogui', ahk, root, data), , , &enginePid)
Check("engine starts", WaitLog('"event":"ready"', 12000))

; A plain Win32 Edit of our own: addressable, unlike Notepad 11's control.
g := Gui("+AlwaysOnTop", "clavo-caret-follow")
g.AddEdit("w420 h100 Multi", "first line`nsecond line")
g.Show("w440 h130")
WinActivate("clavo-caret-follow")
Sleep(400)
g["Edit1"].Focus()
Sleep(900)
Check("popup shows for the test field", WaitLog('"event":"show",', 8000), "last presenter stage: " LastStage())
; A presenter call that never returns takes the engine's timers and journal with it, so the render
; must be shown to have finished, not assumed from the show line.
Check("the presenter finished the render", WaitLog('"event":"presenter-trace","step":"shown"', 3000),
    "last presenter stage: " LastStage())
Sleep(1200)                        ; well past the reposition that follows a show
showY := LastInt(LogText(), "caretY")
; The engine reads the caret from GetGUIThreadInfo, and falls back to the focused control's corner
; when it cannot see one. A fallback is not a caret: the follow refuses it (Engine.Reposition), so
; in a session with no readable caret no driver can make the popup follow, and the follow checks
; below can only fail. Name the environment instead of blaming the timer.
showSrc := LastStr(LogText(), "caretSrc")
canFollow := showSrc = "gti" || showSrc = "caretgetpos"
Check("the engine has a caret it can follow", canFollow,
    "caretSrc " showSrc " on the show line" (canFollow ? "" : ": the popup sits at a fallback position, not a caret; the two follow checks are not run in this session"))
selBefore := SendMessage(0x00B0, 0, 0, "Edit1", "clavo-caret-follow") & 0xFFFF     ; EM_GETSEL: start
from := StrLen(LogText())
if canFollow {
driver := "posted VK_DOWN"
PostMessage(0x0100, 0x28, 0, "Edit1", "clavo-caret-follow")     ; WM_KEYDOWN
PostMessage(0x0101, 0x28, 0, "Edit1", "clavo-caret-follow")     ; WM_KEYUP
Sleep(250)
selAfter := SendMessage(0x00B0, 0, 0, "Edit1", "clavo-caret-follow") & 0xFFFF
if selAfter = selBefore {
    driver := "ControlSend"
    try ControlSend("{Down}", "clavo-caret-follow", "Edit1")
    Sleep(250)
    selAfter := SendMessage(0x00B0, 0, 0, "Edit1", "clavo-caret-follow") & 0xFFFF
}
Check("the caret moved in the field", selAfter != selBefore,
    "selection start " selBefore " -> " selAfter ", driver " driver)

; A posted key moves the selection in the control, but wine does not update the caret rectangle the
; engine reads from it, so the follow cannot see it there. If no follow arrives, try real injected
; input to the control as well, and name whichever driver the follow came from.
followed := WaitLog('"from":"follow"', 1500, from)
if !followed {
    ; The second driver makes the app itself move the caret: insert a line break at it, the way an
    ; editor or an autocomplete would. Nothing of ours goes through the keyboard at all.
    driver := "EM_REPLACESEL"
    nl := "`n"
    SendMessage(0x00C2, 1, StrPtr(nl), "Edit1", "clavo-caret-follow")     ; EM_REPLACESEL, undoable
    Sleep(300)
    selAfter2 := SendMessage(0x00B0, 0, 0, "Edit1", "clavo-caret-follow") & 0xFFFF
    Check("the second driver moved the caret too", selAfter2 != selAfter, "selection start " selAfter " -> " selAfter2)
    followed := WaitLog('"from":"follow"', 5000, from)
}
seg := SubStr(LogText(), from + 1)
Check("the popup followed the caret", followed,
    followed ? "driver " driver : "no follow event; driver " driver ", caret " (selAfter != selBefore ? "did move" : "never moved") ", caretSrc " showSrc)
followY := LastInt(seg, "caretY")
Check("it followed to the new caret, not the old one", followed && followY != "" && followY != showY,
    "caret y " showY " -> " (followY = "" ? "no follow event" : followY))
}   ; canFollow
Check("the engine did not die", !FileExist(data "\engine-error.log"),
    FileExist(data "\engine-error.log") ? SubStr(StrReplace(FileRead(data "\engine-error.log", "UTF-8"), "`n", " "), 1, 180) : "")

try ProcessClose(enginePid)
FileAppend("failed=" failed "`n", resPath, "UTF-8")
ExitApp(failed)
