#Requires AutoHotkey v2.0
; Windows helpers: caret position, active app, password-field detection, clipboard-safe paste.

class Win {
    ; Returns Map("x","y","src") in screen pixels: bottom-left of the caret, else the focused
    ; control origin. src says which: "gti", "caretgetpos", "focus" or "none".
    static CaretPos() {
        P := A_PtrSize
        cb := 24 + 6 * P
        info := Buffer(cb, 0)
        NumPut("UInt", cb, info, 0)
        if DllCall("GetGUIThreadInfo", "UInt", 0, "Ptr", info) {
            hwndCaret := NumGet(info, 8 + 5 * P, "Ptr")
            left := NumGet(info, 8 + 6 * P, "Int")
            bottom := NumGet(info, 8 + 6 * P + 12, "Int")
            right := NumGet(info, 8 + 6 * P + 8, "Int")
            if hwndCaret && (right > left || bottom > 0) {
                pt := Buffer(8, 0)
                NumPut("Int", left, pt, 0), NumPut("Int", bottom, pt, 4)
                if DllCall("ClientToScreen", "Ptr", hwndCaret, "Ptr", pt)
                    return Map("x", NumGet(pt, 0, "Int"), "y", NumGet(pt, 4, "Int"), "src", "gti")
            }
        }
        CoordMode("Caret", "Screen")
        if CaretGetPos(&cx, &cy)
            return Map("x", cx, "y", cy + 18, "src", "caretgetpos")
        ; Last resort: the focused control's top-left. The mouse pointer was the old
        ; fallback and it is a plausible-looking wrong answer: when the caret cannot be
        ; read for a moment, the popup jumped to wherever the pointer happened to be.
        if DllCall("GetGUIThreadInfo", "UInt", 0, "Ptr", info) {
            hwndFocus := NumGet(info, 8 + P, "Ptr")
            if hwndFocus {
                pt := Buffer(8, 0)
                if DllCall("ClientToScreen", "Ptr", hwndFocus, "Ptr", pt)
                    return Map("x", NumGet(pt, 0, "Int"), "y", NumGet(pt, 4, "Int") + 18, "src", "focus")
            }
        }
        return Map("x", 0, "y", 0, "src", "none")
    }

    ; The chord that fired the hotkey is still under the user's fingers when the next keystroke is
    ; sent, and a physical Ctrl or Alt still held turns ^c into Ctrl+Alt+C, which copies nothing.
    ; Wait, briefly and with a cap, for the modifiers to come up before sending.
    static WaitModifiersUp(ms := 800) {
        t := A_TickCount
        while A_TickCount - t < ms {
            if !(GetKeyState("Ctrl") || GetKeyState("Alt") || GetKeyState("Shift")
                || GetKeyState("LWin") || GetKeyState("RWin"))
                return true
            Sleep(10)
        }
        return false
    }

    static ActiveCtx() {
        try {
            hwnd := WinExist("A")
            return Map("hwnd", hwnd, "exe", WinGetProcessName(hwnd), "title", WinGetTitle(hwnd))
        }
        return Map("hwnd", 0, "exe", "", "title", "")
    }

    static IsPasswordField() {
        try {
            h := ControlGetFocus("A")
            if h && (ControlGetStyle(h) & 0x20)       ; ES_PASSWORD
                return InStr(WinGetClass(h), "Edit") ? true : false
        }
        return false
    }

    ; The read-only twin of the check above, and deliberately the same primitive: the focused
    ; control of the active window and its style. A read-only field used to be caught only by
    ; Focus.Detect (GetGUIThreadInfo, then MSAA), and on a real desktop that produced no refusal
    ; at all for a read-only Edit while the password check right beside it worked.
    static IsReadOnlyField() {
        try {
            h := ControlGetFocus("A")
            if h && (ControlGetStyle(h) & 0x800)      ; ES_READONLY
                return InStr(WinGetClass(h), "Edit") ? true : false
        }
        return false
    }

    static IsExcluded(ctx, list) {
        for e in list
            if ctx["exe"] != "" && StrLower(ctx["exe"]) = StrLower(e)
                return true
        return false
    }

    ; Pastes text over the last `erase` typed characters, then restores the previous clipboard.
    ; The user's own clipboard is kept in Win.saved until the restore timer fires. A second paste before
    ; that must not capture our own note text as "the user's clipboard", so the first copy stays.
    static saved := ""
    static restoreFn := ""

    static PasteText(text, erase, restoreMs := 450) {
        if Win.saved = ""
            Win.saved := ClipboardAll()
        A_Clipboard := ""
        A_Clipboard := text
        if !ClipWait(1) {
            Win.RestoreClipboard()
            return false
        }
        if erase > 0
            Send("{Backspace " erase "}")
        Send("^v")
        if Win.restoreFn = ""
            Win.restoreFn := Win.RestoreClipboard.Bind(Win)
        SetTimer(Win.restoreFn, -Max(150, restoreMs))
        return true
    }

    static RestoreClipboard() {
        if Win.saved != "" {
            A_Clipboard := Win.saved
            Win.saved := ""
        }
    }

    static SystemIsLight() {
        try return RegRead("HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "AppsUseLightTheme") = 1
        return true
    }
}
