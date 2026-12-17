#Requires AutoHotkey v2.0
#SingleInstance Force
#Include _harness.ahk
; Pause late-press probe: one press, answered by one route.
;
; Why this exists. While the engine is paused the registered hotkey is the route back, and the
; input hook is the fallback for when that hotkey does not fire. Both can see the same press. If
; the hotkey is delivered late, after the fallback has already resumed, it must be consumed: a
; second pause would put the user back in the trap with no press of their own to explain it.
;
; The engine-only e2e cannot arrange a late delivery, because that means delaying AutoHotkey's own
; hotkey inside the app and the e2e drives the app from outside. So this probe makes one: it
; writes a copy of PromptPocket.ahk whose pause hotkey sleeps before it toggles, runs that copy,
; lets it pause itself on a timer, presses the chord once, and reads the journal.
;
; Timing: PP_PAUSE_LATE_DELAY_MS, else the first argument, else 300 ms. The delay has to be longer
; than the fallback's 150 ms so the fallback wins the race, which is the case under test.
;
; Exit code = failures, via the harness. Never exits 0 on a failed check or on an error.

Harness(A_ScriptDir "\e2e-pause-late-results.txt")

delayMs := EnvGet("PP_PAUSE_LATE_DELAY_MS") != "" ? Integer(EnvGet("PP_PAUSE_LATE_DELAY_MS"))
    : (A_Args.Length >= 1 ? Integer(A_Args[1]) : 300)
ahk := A_Args.Length >= 2 ? A_Args[2] : A_AhkPath
root := A_ScriptDir "\.."
appSrc := root "\PromptPocket.ahk"
appCopy := root "\_pause-late-app.ahk"
data := A_Temp "\pp-pause-late"
logf := data "\events.log"

Group("build the probe app")

q := Chr(34)
hotkeyLine := Format("try Hotkey(cfg[{1}pauseHotkey{1}], (*) => eng.HotkeyToggle())", q)
src := FileRead(appSrc, "UTF-8")
delayed := Format("try Hotkey(cfg[{1}pauseHotkey{1}], (*) => (Sleep({2}), eng.HotkeyToggle()))", q, delayMs)
src := StrReplace(src, hotkeyLine, delayed)
anchor := "eng.RegisterActionHotkeys()"
autoPause := "SetTimer(() => eng.SetPaused(true), -2500)"
src := StrReplace(src, anchor, anchor . "`n" . autoPause)
Check("the app still contains the pause hotkey line to delay", InStr(src, delayed))
Check("the app still contains the start-up anchor for the auto-pause", InStr(src, autoPause))
if FileExist(appCopy)
    try FileDelete(appCopy)
try FileAppend(src, appCopy, "UTF-8")
Check("the probe app was written", FileExist(appCopy))

Group("run it")
try DirDelete(data, 1)
DirCreate(data)
FileCopy(root "\sample\e2e-notes.json", data "\notes.json")
FileAppend('{"logFile":"' StrReplace(logf, "\", "\\") '","clipboardRestoreMs":400}', data "\settings.json", "UTF-8")

Log() => FileExist(logf) ? FileRead(logf, "UTF-8") : ""
Count(needle) => StrSplit(Log(), needle).Length - 1
WaitFor(needle, ms) {
    t := A_TickCount
    while A_TickCount - t < ms {
        if InStr(Log(), needle)
            return true
        Sleep(50)
    }
    return false
}

pid := 0
Run(Format('"{1}" "{2}" --data "{3}" --nogui', ahk, appCopy, data), , , &pid)
Check("the probe engine starts", WaitFor('"event":"ready"', 15000))
Check("the engine paused itself before the press", WaitFor('"event":"paused"', 15000))
pausedBefore := Count('"event":"paused"')

SendLevel(1)
Send("^!p")
Sleep(delayMs + 1200)          ; long enough for the delayed hotkey to have been and gone

Group("one press, one answer")
resumed := Count('"event":"resumed"')
pausedAfter := Count('"event":"paused"')
Check("one press resumed it", resumed = 1)
Check("the late hotkey did not pause it again", pausedAfter = pausedBefore)
journal := Trim(Log())
lastPaused := InStr(journal, '"event":"paused"', , -1)
lastResumed := InStr(journal, '"event":"resumed"', , -1)
Check("the last pause or resume in the journal is a resume", lastResumed > lastPaused)

Cleanup() {
    global pid, appCopy
    try ProcessClose(pid)
    try FileDelete(appCopy)
}
Cleanup()
Done()
