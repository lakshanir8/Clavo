#Requires AutoHotkey v2.0
; One-shot MSAA probe. The engine runs this in its own process and never calls oleacc itself.
;
; An access violation inside another app's accessibility object cannot be caught by try/catch:
; it ends the process that made the call. The engine used to make that call from a 200 ms timer,
; so one broken app could take Clavo down mid-show - run 50199107844, "Invalid memory read/write"
; in acc.accFocus, from Focus.Detect on a timer. Now the engine asks this probe: if the call
; faults, this process dies, the engine sees no answer, writes one msaa-fault line for that app
; and stops asking it. Detection degrades to "not a text field"; the engine keeps running.
;
; Usage: AutoHotkey64.exe src\MsaaProbe.ahk <hwnd> <outfile>
; Writes {"ok":1,"role":R,"state":S} or {"ok":0} to outfile, then exits 0.
; Exit code 4 means the test hook below ran.
#Include Json.ahk
#Include Focus.ahk

out := A_Args.Length >= 2 ? A_Args[2] : ""
; The fault hook below is shipped, on purpose. It is kept rather than compiled out because it is
; what makes "the probe dies and the engine does not" testable on every run instead of once by
; hand. It is safe to ship: it lives in this probe process, which the engine starts with no
; arguments and kills after 400 ms, and it needs the environment variable set to exactly 1 or av.
; Nothing in the app sets it, and if anything did, the worst it can do is make this process exit
; without an answer - the engine journals one msaa-fault line for the app and keeps running.
fault := EnvGet("CLAVO_MSAA_PROBE_FAULT")
if fault = "1" || fault = "av" {
    ; Test hook, set by tests\e2e-msaa-fault.ahk and by nothing else. Two ways to die, and the
    ; difference matters:
    ;   =1   the deterministic one CI runs: exit without an answer, so the engine's handling of a
    ;        probe that died is exercised every run, with nothing that can block.
    ;   =av  the real thing: an access violation inside a COM call on a pointer that is not a COM
    ;        object. SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX ends this process silently
    ;        rather than leaving a crash dialog behind. Run it by hand on a real PC to watch the
    ;        containment; wine's crash handler blocks on it, so CI does not.
    if fault = "av" {
        DllCall("SetErrorMode", "UInt", 0x0003)
        try acc := ComValue(9, 0x10)
        try acc.accFocus
    }
    ExitApp(4)
}
hwnd := A_Args.Length >= 1 ? Integer(A_Args[1]) : 0
res := ""
try res := Focus.MsaaFocusRoleState(hwnd)
txt := IsObject(res)
    ? Json.Stringify(Map("ok", 1, "role", res["role"], "state", res["state"]), "", "")
    : Json.Stringify(Map("ok", 0), "", "")
if out != ""
    try FileAppend(txt "`n", out, "UTF-8")
ExitApp(0)
