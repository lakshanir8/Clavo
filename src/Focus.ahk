#Requires AutoHotkey v2.0
; Typing-bar / search-bar detection: is the keyboard focus on an editable text field?
; Win32 control classes first (fast), MSAA (oleacc) as the fallback for browsers and
; other custom-drawn apps. ClassifyWin32/ClassifyMsaa are pure and unit-tested;
; Detect touches the live desktop and never throws.

class Focus {
    ; Win32 edit-control styles
    static ES_PASSWORD := 0x20
    static ES_READONLY := 0x800
    ; MSAA constants
    static ROLE_TEXT := 42                 ; ROLE_SYSTEM_TEXT
    static STATE_UNAVAILABLE := 0x1
    static STATE_READONLY := 0x40
    static STATE_PROTECTED := 0x20000000   ; password fields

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

    ; "edit" | "password" | "readonly" | "" (not an editable text element)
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
    static MsaaFocusRoleState(hwnd) {
        static IID := 0
        if !IID {
            IID := Buffer(16, 0)   ; IID_IDispatch 00020400-0000-0000-C000-000000000046
            NumPut("UInt", 0x00020400, "UShort", 0, "UShort", 0,
                "UChar", 0xC0, "UChar", 0, "UChar", 0, "UChar", 0,
                "UChar", 0, "UChar", 0, "UChar", 0, "UChar", 0x46, IID, 0)
        }
        hr := DllCall("oleacc\AccessibleObjectFromWindow", "Ptr", hwnd, "UInt", 0xFFFFFFFC, "Ptr", IID, "Ptr*", &pacc := 0, "Int")
        if hr != 0 || !pacc
            return ""
        acc := ComValue(9, pacc)   ; wraps and owns the pointer
        child := 0
        try f := acc.accFocus
        catch
            return ""
        if IsObject(f)
            acc := f
        else if (f is Integer) && f > 0
            child := f
        role := 0, state := 0
        try role := Integer(acc.accRole(child))
        catch
            return ""
        try state := Integer(acc.accState(child))
        return Map("role", role, "state", state)
    }

    ; Current text of a focused field (Win32 control text, MSAA accValue fallback),
    ; capped to the LAST maxChars characters. Used as AI-ghost context; memory only.
    ; Never call this on a password/read-only field - Detect() classifies first.
    static FieldText(hwnd, maxChars := 1200) {
        s := ""
        try s := ControlGetText(hwnd)          ; control params take a raw HWND
        if s = "" {
            rs := Focus.MsaaFocusRoleState(hwnd)
            if IsObject(rs) {
                h := hwnd, child := 0
                try {
                    IID := Buffer(16, 0)
                    NumPut("UInt", 0x00020400, "UShort", 0, "UShort", 0,
                        "UChar", 0xC0, "UChar", 0, "UChar", 0, "UChar", 0,
                        "UChar", 0, "UChar", 0, "UChar", 0, "UChar", 0x46, IID, 0)
                    if DllCall("oleacc\AccessibleObjectFromWindow", "Ptr", h, "UInt", 0xFFFFFFFC, "Ptr", IID, "Ptr*", &pacc := 0, "Int") = 0 && pacc {
                        acc := ComValue(9, pacc)
                        try f := acc.accFocus
                        if IsObject(f)
                            acc := f
                        else if (f is Integer) && f > 0
                            child := f
                        try s := String(acc.accValue(child))
                    }
                }
            }
        }
        return maxChars > 0 && StrLen(s) > maxChars ? SubStr(s, -maxChars) : s
    }

    ; Live check: Map("kind","edit|password|readonly","hwnd",h,"src","win32|msaa") or "".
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
        rs := Focus.MsaaFocusRoleState(h)
        if IsObject(rs) {
            k := Focus.ClassifyMsaa(rs["role"], rs["state"])
            if k != ""
                return Map("kind", k, "hwnd", h, "src", "msaa")
        }
        return ""
    }
}
