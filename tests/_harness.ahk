#Requires AutoHotkey v2.0
; Shared test harness: a failing run fails loudly and quickly, it never hangs.
;
; AutoHotkey opens a modal dialog on an unhandled error. In CI a dialog nobody can dismiss
; is indistinguishable from a hang: the model-layer branch lost a whole windows job to
; exactly that, and a missing #Include looked identical to a deadlock. So:
;   - every group prints a marker to stdout and to the results file as it starts,
;   - every check is written out the moment it runs, so a killed run still shows where it got to,
;   - an unhandled error prints its stack, writes it to the results file, and exits 3.
;
; Use:
;   #Include _harness.ahk
;   Harness(A_ScriptDir "\unit-x-results.txt")
;   Group("what is being tested")
;   Check("name", condition)
;   ...
;   Done()

global H_Results := "", H_Group := "(start)", H_Passed := 0, H_Failed := 0

Say(text) {
    FileAppend(text "`n", "*", "UTF-8-RAW")     ; stdout, unbuffered
}

Note(text) {
    global H_Results
    if H_Results != ""
        FileAppend(text "`n", H_Results, "UTF-8")
}

Harness(path) {
    global H_Results, H_Group, H_Passed, H_Failed
    H_Results := path
    H_Group := "(start)"
    H_Passed := 0
    H_Failed := 0
    ; Only delete a file that is there. FileDelete on a path that does not exist is a no-op
    ; on Windows but blocks indefinitely on some Windows API layers (wine), and a test
    ; harness that can block on its first statement hides every real result behind a hang.
    if FileExist(path)
        try FileDelete(path)
    OnError(Crash)
    Say("harness: " path)
}

Group(name) {
    global H_Group
    H_Group := name
    Note("== " name)
    Say("== " name)
}

Crash(e, mode) {
    global H_Group
    Note("CRASH after '" H_Group "': " e.Message " | " e.What " | line " e.Line "`n" e.Stack)
    Say("CRASH after '" H_Group "': " e.Message " | line " e.Line)
    ExitApp(3)
}

; extra is written only on failure: what was actually seen, so a red run says why without a rerun.
Check(name, cond, extra := "") {
    global H_Passed, H_Failed, H_Group
    line := (cond ? "PASS " : "FAIL ") name (extra != "" ? "  [" extra "]" : "")
    if cond
        H_Passed++
    else {
        H_Failed++
        Say("FAIL " name "   (in " H_Group ")" (extra != "" ? "  [" extra "]" : ""))
    }
    Note(line)
}

Throws(fn) {
    try fn()
    catch
        return true
    return false
}

Done() {
    global H_Passed, H_Failed
    Note("passed=" H_Passed " failed=" H_Failed)
    Say("passed=" H_Passed " failed=" H_Failed)
    ExitApp(H_Failed)
}
