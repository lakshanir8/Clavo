#Requires AutoHotkey v2.0
#Include Json.ahk
; Typing-bar / search-bar detection: is the keyboard focus on an editable text field?
; Win32 control classes first (fast), MSAA (oleacc) as the fallback for browsers and other
; custom-drawn apps - but that fallback runs in a separate process (src\MsaaProbe.ahk).
; An access violation inside another app's accessible object ends the process that called it,
; and that must never be the engine: it used to run on a 200 ms timer and took Clavo down
; mid-show (run 50199107844, "Invalid memory read/write" in acc.accFocus).
; ClassifyWin32/ClassifyMsaa are pure and unit-tested; Detect touches the live desktop and
; never throws.

class Focus {
    ; Win32 edit-control styles
    static ES_PASSWORD := 0x20
    static ES_READONLY := 0x800
    ; MSAA constants
    static ROLE_TEXT := 42                 ; ROLE_SYSTEM_TEXT
    static STATE_UNAVAILABLE := 0x1
    static STATE_READONLY := 0x40
    static STATE_PROTECTED := 0x20000000   ; password fields

    ; Out-of-process MSAA
    static ProbeMs := 400                  ; a probe slower than this counts as a fault
    static ProbeCacheMs := 5000            ; one answer per window per five seconds
    static SlowCacheMs := 15000            ; a probe that hung is retried later, not blocked
    static MsaaCache := Map()              ; hwnd -> Map("at", tick, "det", result)
    static MsaaBlocked := Map()            ; lower exe -> 1, after a probe faulted for that app

    ; "edit" | "password" | "readonly" | "" (not a known editable class)
    static ClassifyWin32(class, style) {
        cls := StrLower(class)
        editable := cls = "edit" || cls = "scintilla" || SubStr(cls, 1, 8) = "richedit"
        if !editable
            return ""
        if style & Focus.ES_PASSWORD
            return "password"
        if style & Focus.ES_READONLY
            return "readonly"
        return "edit"
    }

    ; "edit" | "password" | "readonly" | "" (not a known editable text element)
    static ClassifyMsaa(role, state) {
        if role != Focus.ROLE_TEXT
            return ""
        if state & Focus.STATE_PROTECTED
            return "password"
        if state & Focus.STATE_UNAVAILABLE
            return ""
        if state & Focus.STATE_READONLY
            return "readonly"
        return "edit"
    }

    ; Focused control hwnd of the foreground thread (0 when none).
    ; GetGUIThreadInfo with idThread 0 reads the foreground thread (same call CaretPos uses).
    static FocusHwnd() {
        cb := 24 + 6 * A_PtrSize
        info := Buffer(cb, 0)
        NumPut("UInt", cb, info, 0)
        if !DllCall("GetGUIThreadInfo", "UInt", 0, "Ptr", info)
            return 0
        return NumGet(info, 8 + A_PtrSize, "Ptr")   ; hwndFocus
    }

    ; MSAA role+state of the focused element inside hwnd, or "" on any failure.
    ; Called only from the probe process (src\MsaaProbe.ahk). Every call into the other app's
    ; object is guarded, and every failure returns "" - "I do not know" - rather than a guess,
    ; so detection degrades instead of claiming a field is editable when it is not. The one
    ; failure a guard cannot stop is an access violation inside the call itself; that is why
    ; this runs out of process.
    static MsaaFocusRoleState(hwnd) {
        if !hwnd
            return ""
        alive := 0
        try alive := DllCall("IsWindow", "Ptr", hwnd, "Int")   ; a stale hwnd is the commonest fault
        if !alive
            return ""
        static IID := 0
        if !IID {
            IID := Buffer(16, 0)   ; IID_IDispatch 00020400-0000-0000-C000-000000000046
            NumPut("UInt", 0x00020400, "UShort", 0, "UShort", 0,
                "UChar", 0xC0, "UChar", 0, "UChar", 0, "UChar", 0,
                "UChar", 0, "UChar", 0, "UChar", 0, "UChar", 0x46, IID, 0)
        }
        hr := 1, pacc := 0
        try hr := DllCall("oleacc\AccessibleObjectFromWindow", "Ptr", hwnd, "UInt", 0xFFFFFFFC, "Ptr", IID, "Ptr*", &pacc, "Int")
        catch
            return ""
        if hr != 0 || !pacc
            return ""
        acc := ComValue(9, pacc)   ; wraps and owns the pointer
        child := 0, f := 0
        try f := acc.accFocus      ; the call that faulted the engine; it faults the probe now
        catch
            return ""
        if IsObject(f)
            acc := f
        else if (f is Integer) && f > 0
            child := f
        else
            return ""
        role := 0
        try role := Integer(acc.accRole(child))
        catch
            return ""
        state := 0
        try state := Integer(acc.accState(child))
        catch
            return ""
        return Map("role", role, "state", state)
    }

    ; Current text of a focused field, capped to the LAST maxChars characters.
    ; Win32 control text only: the MSAA/oleacc accFocus+accValue path hard-crashes
    ; on some controls (Notepad's RichEditD2DPT: "Invalid memory read/write"), and
    ; browser fields are covered by the shell's UIA context push instead.
    ; Used as AI-ghost context; memory only. Never call this on a password/read-only
    ; field - Detect() classifies first.
    static FieldText(hwnd, maxChars := 1200) {
        s := ""
        try s := ControlGetText(hwnd)          ; control params take a raw HWND
        return maxChars > 0 && StrLen(s) > maxChars ? SubStr(s, -maxChars) : s
    }

    static ProbePath() => A_ScriptDir "\src\MsaaProbe.ahk"

    ; Which interpreter runs the probe. Never assume A_AhkPath: in a compiled build it can be the
    ; app's own exe, and launching that would start a second Clavo instead of a probe - focus
    ; detection would die on every real machine while CI, which runs the script form, stayed green.
    ; So the interpreter is looked for beside the app and accepted only if it is named like an
    ; AutoHotkey interpreter, exists, and is not the app itself. Pure: unit-tested.
    static PickInterpreter(candidates, selfPath) {
        self := StrLower(Trim(String(selfPath)))
        for c in candidates {
            p := Trim(String(c))
            if p = ""
                continue
            if self != "" && StrLower(p) = self      ; never the running app
                continue
            parts := StrSplit(p, "\")
            name := StrLower(parts[parts.Length])
            if name != "autohotkey64.exe" && name != "autohotkey32.exe"
                continue
            if !FileExist(p)
                continue
            return Map("ok", 1, "exe", p)
        }
        return Map("ok", 0, "why", "no AutoHotkey interpreter beside the app")
    }

    ; The install folder first (that is the copy the installer lays down and the shortcut points
    ; at), then A_AhkPath when this is a script rather than a compiled build.
    static ResolveInterpreter() {
        cands := [A_ScriptDir "\AutoHotkey64.exe", A_ScriptDir "\AutoHotkey32.exe"]
        if !A_IsCompiled && A_AhkPath != ""
            cands.Push(A_AhkPath)
        return Focus.PickInterpreter(cands, A_IsCompiled ? A_ScriptFullPath : "")
    }

    ; MSAA through a separate process. Returns Map("ok",1,"role",R,"state",S) or
    ; Map("ok",0,"why",...). Never throws: anything wrong is an answer of "unknown".
    static MsaaViaProbe(hwnd) {
        it := Focus.ResolveInterpreter()
        if !it["ok"]
            return Map("ok", 0, "why", it["why"])
        probe := Focus.ProbePath()
        if !FileExist(probe)
            return Map("ok", 0, "why", "the probe script is missing")
        out := A_Temp "\clavo-msaa-" ProcessExist() "-" hwnd ".json"
        if FileExist(out)
            try FileDelete(out)
        pid := 0
        try Run(Format('"{1}" "{2}" {3} "{4}"', it["exe"], probe, hwnd, out), , "Hide", &pid)
        catch
            return Map("ok", 0, "why", "the probe would not start")
        t := A_TickCount
        while ProcessExist(pid) && A_TickCount - t < Focus.ProbeMs
            Sleep(10)
        if ProcessExist(pid) {
            try ProcessClose(pid)
            return Map("ok", 0, "why", "the probe hung")
        }
        if !FileExist(out)
            return Map("ok", 0, "why", "the probe died")   ; a fault in the other app took it
        txt := ""
        try txt := Trim(FileRead(out, "UTF-8"))
        try FileDelete(out)
        doc := ""
        try doc := Json.Parse(txt)
        catch
            return Map("ok", 0, "why", "the probe wrote junk")
        if !(doc is Map) || !doc.Has("ok") || !doc["ok"]
            return Map("ok", 0, "why", "the probe found no element")
        return Map("ok", 1, "role", Integer(doc["role"]), "state", Integer(doc["state"]))
    }

    ; Has this app already faulted a probe? Then it is never probed again.
    static MsaaBlockedFor(hwnd) {
        if Focus.MsaaBlocked.Count = 0
            return false
        exe := ""
        try exe := WinGetProcessName("ahk_id " hwnd)
        return exe != "" && Focus.MsaaBlocked.Has(StrLower(exe))
    }

    static BlockMsaa(exe) {
        e := Trim(String(exe))
        if e != ""
            Focus.MsaaBlocked[StrLower(e)] := 1
    }

    ; Live check: Map("kind","edit|password|readonly","hwnd",h,"src","win32|msaa") or "".
    ; A window whose probe faulted comes back as Map("src","msaa-fault","why",...), which the
    ; engine journals once per app; a blocked app comes back as Map("src","msaa-blocked").
    static Detect() {
        h := Focus.FocusHwnd()
        if !h
            return ""
        cls := "", style := 0
        try cls := WinGetClass("ahk_id " h)
        try style := ControlGetStyle(h)   ; control params take a raw HWND ("ahk_id" form fails)
        k := Focus.ClassifyWin32(cls, style)
        if k != ""
            return Map("kind", k, "hwnd", h, "src", "win32")
        ; Only child windows are worth a probe. If the focused hwnd is itself a top-level window,
        ; nothing inside it holds the keyboard focus, so MSAA has nothing to report and the probe
        ; would cost a process to learn that. Browsers and Electron apps focus a child window
        ; (the render widget), so they still get asked.
        root := 0
        try root := DllCall("GetAncestor", "Ptr", h, "UInt", 2, "Ptr")   ; GA_ROOT
        if root = h
            return ""
        ; Not a Win32 text class: ask MSAA, out of process, and remember the answer for a moment
        ; (the timer asks every 200 ms; a process per tick would be absurd).
        if Focus.MsaaBlockedFor(h)
            return Map("kind", "", "hwnd", h, "src", "msaa-blocked")
        now := A_TickCount
        if Focus.MsaaCache.Has(h) {
            c := Focus.MsaaCache[h]
            if now - c["at"] < c["ttl"]
                return c["det"]
        }
        rs := Focus.MsaaViaProbe(h)
        if !rs["ok"] {
            det := Map("kind", "", "hwnd", h, "src", "msaa-fault", "why", rs["why"])
            ; A probe that hung is slow, not broken: ask again later rather than writing the app
            ; off. A probe that died is broken: the engine blocks it after one line.
            ttl := rs["why"] = "the probe hung" ? Focus.SlowCacheMs : Focus.ProbeCacheMs
            Focus.MsaaCache[h] := Map("at", now, "ttl", ttl, "det", det)
            return det
        }
        k2 := Focus.ClassifyMsaa(rs["role"], rs["state"])
        det := k2 = "" ? "" : Map("kind", k2, "hwnd", h, "src", "msaa")
        Focus.MsaaCache[h] := Map("at", now, "ttl", Focus.ProbeCacheMs, "det", det)
        return det
    }
}
