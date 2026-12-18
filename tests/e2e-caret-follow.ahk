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
; A skipped check is not a pass: it says the case was not exercised here, so nobody reads green
; where nothing was proven.
Skip(name, why) {
    global resPath
    FileAppend("SKIP " name "  [" why "]`n", resPath, "UTF-8")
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
; The OS caret rectangle for the foreground thread: the same read the engine does, so the test can
; say whether the rectangle moved when the selection did.
CaretRect() {
    info := Buffer(24 + 6 * A_PtrSize, 0)
    NumPut("UInt", 24 + 6 * A_PtrSize, info, 0)
    if !DllCall("GetGUIThreadInfo", "UInt", 0, "Ptr", info)
        return "no gti"
    l := NumGet(info, 8 + 6 * A_PtrSize, "Int"), t := NumGet(info, 8 + 6 * A_PtrSize + 4, "Int")
    r := NumGet(info, 8 + 6 * A_PtrSize + 8, "Int"), b := NumGet(info, 8 + 6 * A_PtrSize + 12, "Int")
    return l "," t "," r "," b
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
; Focusing an Edit selects all of its text, so the caret starts at the end of the field. Collapse
; the selection to the start first: the case below is about a caret that really moves, and a
; selection that only collapses leaves the caret where it was.
SendMessage(0x00B1, 0, 0, "Edit1", "clavo-caret-follow")        ; EM_SETSEL 0,0
Sleep(500)
selBefore := SendMessage(0x00B0, 0, 0, "Edit1", "clavo-caret-follow") & 0xFFFF     ; EM_GETSEL: start
from := StrLen(LogText())
if canFollow {
; Case 1: the app moves its own caret with a posted key, the way a programmatic edit or an
; autocomplete moves one. On some layers the OS caret rectangle stays where it was while the
; selection moves, and then a follow that reads only the rectangle sees nothing; the engine asks
; the control itself in that case (EM_GETSEL + EM_POSFROMCHAR), and that is what this asserts.
rectA := CaretRect()
prevY := LastInt(LogText(), "caretY")        ; where the popup was before this key
driver := "posted VK_DOWN"
PostMessage(0x0100, 0x28, 0, "Edit1", "clavo-caret-follow")     ; WM_KEYDOWN
PostMessage(0x0101, 0x28, 0, "Edit1", "clavo-caret-follow")     ; WM_KEYUP
Sleep(400)
selAfter := SendMessage(0x00B0, 0, 0, "Edit1", "clavo-caret-follow") & 0xFFFF
rectB := CaretRect()
Check("the caret moved in the field", selAfter != selBefore,
    "selection start " selBefore " -> " selAfter ", driver " driver)
followed := WaitLog('"from":"follow"', 2500, from)
seg := SubStr(LogText(), from + 1)
src1 := LastStr(seg, "caretSrc")
if rectA = rectB {
    ; Only this branch can prove the control-measured path, so it is the only one that passes.
    Check("the popup followed a caret the OS rectangle did not report", followed,
        "selection " selBefore " -> " selAfter ", OS caret rect " rectA " -> " rectB " (static), driver " driver ", caretSrc " src1)
    Check("the follow came from the control, not from the rectangle",
        followed && src1 = "em", "caretSrc " src1 " (em is the only acceptable answer here)")
} else {
    Skip("the popup followed a caret the OS rectangle did not report",
        "the rectangle tracked the caret here (" rectA " -> " rectB "), so the control-measured path was not exercised; the unit case covers it")
    Skip("the follow came from the control, not from the rectangle", "the rectangle moved")
}
followY := LastInt(seg, "caretY")
Check("it followed to the new caret, not the old one", followed && followY != "" && followY != prevY,
    "caret y " prevY " -> " (followY = "" ? "no follow event" : followY) ", caretSrc " src1)

; Case 2: the caret is at end-of-text, where EM_POSFROMCHAR answers -1 for the caret index itself.
; The position must be measured rather than taken from that answer: -1 would arrive here as 65535.
from2 := StrLen(LogText())
PostMessage(0x0100, 0x23, 0, "Edit1", "clavo-caret-follow")     ; WM_KEYDOWN VK_END
PostMessage(0x0101, 0x23, 0, "Edit1", "clavo-caret-follow")     ; WM_KEYUP
Sleep(400)
selEnd := SendMessage(0x00B0, 0, 0, "Edit1", "clavo-caret-follow") & 0xFFFF
textLen := SendMessage(0x000E, 0, 0, "Edit1", "clavo-caret-follow")   ; WM_GETTEXTLENGTH: the
; control counts CRLF, AHK's Value does not, so the control answers this one
Check("the caret sits at end-of-text for the end case", selEnd = textLen,
    "selection " selEnd ", text length " textLen)
followed2 := WaitLog('"from":"follow"', 2500, from2)
seg2 := SubStr(LogText(), from2 + 1)
cx := LastInt(seg2, "caretX"), cy := LastInt(seg2, "caretY")
src2 := LastStr(seg2, "caretSrc")
if rectA != rectB && src2 != "em" {
    Skip("the end-of-text caret is measured, not taken from the -1 answer",
        "this run followed the rectangle (caretSrc " src2 "), so the -1 case was not exercised; the unit case covers it")
} else {
    Check("the end-of-text caret is measured, not taken from the -1 answer",
        followed2 && src2 = "em" && cx > 0 && cy > 0 && cx != 65535 && cy != 65535,
        "caretX " cx " caretY " cy " caretSrc " src2 " (65535 is the -1 EM_POSFROMCHAR answer)")
}
}   ; canFollow
Check("the engine did not die", !FileExist(data "\engine-error.log"),
    FileExist(data "\engine-error.log") ? SubStr(StrReplace(FileRead(data "\engine-error.log", "UTF-8"), "`n", " "), 1, 180) : "")

try ProcessClose(enginePid)
FileAppend("failed=" failed "`n", resPath, "UTF-8")
ExitApp(failed)
