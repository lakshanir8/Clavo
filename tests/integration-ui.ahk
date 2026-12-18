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
LastInt(s, key) {
    out := "", pos := 1
    while RegExMatch(s, '"' key '":(-?\d+)', &m, pos) {
        out := m[1]
        pos := m.Pos + m.Len
    }
    return out
}
NumField(line, key) {
    ; the leading quote keeps "x" from matching inside "caret_x"
    if RegExMatch(line, '"' key '":(-?\d+)', &m)
        return Integer(m[1])
    return ""
}
; A placement is right when the card is next to the caret: its top on the caret line (placed
; below) or its bottom just above it (placed above, with the shell's 28 px gap). The old checks
; demanded the window sit exactly on the caret point, which a card that has to flip above the line
; never does, so a correct flip read as a placement defect.
Adjacent(line) {
    x := NumField(line, "x"), y := NumField(line, "y"), h := NumField(line, "h")
    cx := NumField(line, "caret_x"), cy := NumField(line, "caret_y")
    if cx = "" || cx = -1 || x = "" || y = "" || h = ""
        return false
    return x = cx && (y = cy || y + h + 28 = cy)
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
Check("engine shows results", WaitLog('"event":"show",', 8000))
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
Check("esc hides popup", WaitLog('"event":"hide",', 4000))

; 4. the popup follows the caret when the app moves it after the show.
; Notepad on Windows 11 does not expose an addressable edit control: on the runner ControlSend
; could not find one, this fell back to moving the window, and moving the window leaves the caret
; at the same client position, so the engine had nothing new to follow. A plain Win32 Edit of our
; own can be addressed, so the driver is that field: focus it, let the popup show, post the key
; straight to the control (the engine's hotkeys never see it, and unlike ControlSend a posted key
; needs no focus and cannot block on another thread), prove the caret really moved, then wait for
; the follow. The proof comes first so a run that never moved the caret says that, instead of
; printing an empty arrow.
g := Gui("+AlwaysOnTop", "clavo-caret-move")
g.AddEdit("w420 h100 Multi", "first line`nsecond line")
g.Show("w440 h130")
WinActivate("clavo-caret-move")
Sleep(400)
g["Edit1"].Focus()
Sleep(900)
Check("popup shows for the test field", WaitLog('"event":"show",', 8000))
Sleep(1200)                        ; well past the reposition that follows a show
beforeX := LastInt(LogText(), "caretX")
beforeY := LastInt(LogText(), "caretY")
slFrom := FileExist(shellLog) ? StrLen(FileRead(shellLog, "UTF-8")) : 0
selBefore := SendMessage(0x00B0, 0, 0, "Edit1", "clavo-caret-move") & 0xFFFF    ; EM_GETSEL: start
driver := "posted VK_DOWN"
PostMessage(0x0100, 0x28, 0, "Edit1", "clavo-caret-move")     ; WM_KEYDOWN
PostMessage(0x0101, 0x28, 0, "Edit1", "clavo-caret-move")     ; WM_KEYUP
Sleep(250)
selAfter := SendMessage(0x00B0, 0, 0, "Edit1", "clavo-caret-move") & 0xFFFF
Check("the caret moved in the field", selAfter != selBefore, "selection start " selBefore " -> " selAfter ", driver " driver)
; A posted key moves the selection in the control but does not always move the caret rectangle the
; engine reads, so if no follow arrives the app itself moves the caret: a line break inserted at it,
; the way an editor or an autocomplete would, with nothing of ours going through the keyboard.
movedLine := ""
t := A_TickCount
while A_TickCount - t < 1500 {
    if FileExist(shellLog) {
        sl2 := FileRead(shellLog, "UTF-8")
        if StrLen(sl2) > slFrom {
            for line in StrSplit(SubStr(sl2, slFrom + 1), "`n")
                if InStr(line, '"event":"moved"')
                    movedLine := line
        }
    }
    if movedLine != ""
        break
    Sleep(100)
}
if movedLine = "" {
    driver := "EM_REPLACESEL"
    nl := "`n"
    SendMessage(0x00C2, 1, StrPtr(nl), "Edit1", "clavo-caret-move")     ; EM_REPLACESEL, undoable
    Sleep(300)
    selAfter2 := SendMessage(0x00B0, 0, 0, "Edit1", "clavo-caret-move") & 0xFFFF
    Check("the second driver moved the caret too", selAfter2 != selAfter, "selection start " selAfter " -> " selAfter2)
}
t := A_TickCount
while A_TickCount - t < 5000 {
    if FileExist(shellLog) {
        sl2 := FileRead(shellLog, "UTF-8")
        if StrLen(sl2) > slFrom {
            for line in StrSplit(SubStr(sl2, slFrom + 1), "`n")
                if InStr(line, '"event":"moved"')
                    movedLine := line
        }
    }
    if movedLine != ""
        break
    Sleep(100)
}
Check("the popup followed a caret move made after the show", movedLine != "",
    movedLine != "" ? "driver " driver : "no moved event; driver " driver ", caret " (selAfter != selBefore ? "did move" : "never moved"))
newY := NumField(movedLine, "caret_y")
; "The new caret" is the caret's position pair, not its y: a driver that moves the caret along one
; line changes x and leaves y where it was, so demanding a different y fails on a correct follow.
Check("the followed popup sits at the new caret",
    movedLine != "" && Adjacent(movedLine) && (NumField(movedLine, "caret_x") != beforeX || newY != beforeY),
    "driver " driver ", caret y " beforeY " -> " (newY = "" ? "no moved event" : newY))
Send("{Esc}")
Sleep(300)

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
    x := NumField(line, "x"), y := NumField(line, "y"), h := NumField(line, "h")
    cx := NumField(line, "caret_x"), cy := NumField(line, "caret_y")
    if cx = "" || cx = -1 {
        noCaret++
        continue
    }
    seen[cx] := 1
    if !(x = cx && (y = cy || y + h + 28 = cy)) {
        offCaret++
        if firstBad = ""
            firstBad := "first mismatch: popup " x "," y " h" h " vs caret " cx "," cy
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
