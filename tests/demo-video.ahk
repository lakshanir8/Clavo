#Requires AutoHotkey v2.0
#SingleInstance Force
OnError((e, m) => 1)
; Paced demo for the video: real Notepad + real engine + real shell popup.
; Slow keystrokes and pauses so each step is readable at 10 fps.
SendLevel(1)
ahk := A_Args[1]
shell := A_Args[2]
root := A_ScriptDir "\.."
data := A_Temp "\pp-demo"
try DirDelete(data, 1)
DirCreate(data)
FileCopy(root "\sample\e2e-notes.json", data "\notes.json")
logf := data "\events.log"
FileAppend('{"logFile":"' StrReplace(logf, "\", "\\") '","clipboardRestoreMs":400}', data "\settings.json", "UTF-8")

WaitLog(needle, ms := 4000) {
    global logf
    t := A_TickCount
    while A_TickCount - t < ms {
        if FileExist(logf) && InStr(FileRead(logf, "UTF-8"), needle)
            return true
        Sleep(50)
    }
    return false
}
TypeSlow(text, perChar := 450) {
    Loop Parse, text {
        Send(A_LoopField)
        Sleep(perChar)
    }
}

Mark(step) {
    global data
    FileAppend(step " " A_TickCount "`n", data "\demo-progress.txt", "UTF-8")
}

cmdline := '"' shell '" --log "' data '\shell-events.ndjson" --engine "' ahk '" --engine-args "' root '\PromptPocket.ahk --headless --data ' data '"'
Run(cmdline, , , &shellPid)
Mark('ready')

Run("notepad.exe")
WinWait("ahk_exe notepad.exe", , 10)
WinActivate("ahk_exe notepad.exe")
WinMove(60, 60, 760, 460, "ahk_exe notepad.exe")
Mark('notepad')
Sleep(2500)                       ; orient: blank Notepad

Mark('beat1-type')
TypeSlow("depl")                  ; popup follows the caret, one match
Sleep(2500)
Mark('beat1-tab')
Send("{Tab}")                     ; paste the top match
Sleep(1800)

Send("{Enter}{Enter}")
Sleep(600)
TypeSlow("alp")                   ; two matches
Sleep(1500)
Mark('beat2-down')
Send("{Down}")                    ; arrow to the second match
Sleep(1500)
Send("{Tab}")                     ; paste it
Sleep(1800)

Send("{Enter}{Enter}")
Sleep(600)
Mark('beat3-nomatch')
TypeSlow("zzz")                   ; no match: nothing pops up
Sleep(2200)
Send("^a{Delete}")                ; clear for the last beat
Sleep(800)

TypeSlow("depl")                  ; popup again
Sleep(1800)
Mark('beat4-esc')
Send("{Esc}")                     ; dismiss without pasting
Sleep(1500)

Mark('beat5-mgr')
try ProcessClose("notepad.exe")
try ProcessClose(shellPid)
Sleep(1000)
try ProcessClose(WinGetPID("PromptPocketEngine"))   ; orphan engine 1 holds the command window name
Sleep(500)
mgrCmd := '"' shell '" --selftest-mgr --log "' data '\mgr-shell-events.ndjson" --engine "' ahk '" --engine-args "' root '\PromptPocket.ahk --headless --data ' data '"'
Run(mgrCmd, , , &mgrPid)          ; real manager: notes list, save ack, Help tab
ProcessWaitClose(mgrPid, 40)
Sleep(600)

Mark('done')
ExitApp(0)
