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
                    return Map("x", NumGet(pt, 0, "Int"), "y", NumGet(pt, 4, "Int"), "src", "gti",
                        "h", bottom - NumGet(info, 8 + 6 * P + 4, "Int"))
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

    ; A cross-process message with a timeout. A control in a hung app must not take the engine with
    ; it: a plain SendMessage can block until that app answers or the system gives up on it.
    static SendMsg(hwnd, msg, wParam := 0, lParam := 0, timeout := 50) {
        res := 0
        ok := DllCall("SendMessageTimeoutW", "Ptr", hwnd, "UInt", msg, "Ptr", wParam, "Ptr", lParam,
            "UInt", 0x0002, "UInt", timeout, "Ptr*", &res)     ; SMTO_ABORTIFHUNG
        return ok ? res : ""
    }

    ; The selection inside a plain Win32 Edit as EM_GETSEL packs it: the low word is where the
    ; selection starts, the high word where the caret sits. The whole value, not only the caret, so
    ; a selection that collapses or extends is seen as a change even when the caret index is the
    ; same. "" when the control is not an Edit, or does not answer in time.
    static CaretSel(hwnd) {
        if !hwnd || !DllCall("IsWindow", "Ptr", hwnd)
            return ""
        cls := ""
        try cls := WinGetClass("ahk_id " hwnd)
        if cls != "Edit"
            return ""
        r := Win.SendMsg(hwnd, 0x00B0)                       ; EM_GETSEL
        if r = ""
            return ""
        return Integer(r)
    }

    ; Where the control itself says its caret is, in screen coordinates, for the case the thread's
    ; caret rectangle misses: a control can move its own selection - a key posted to it, a
    ; programmatic edit - and leave that rectangle where it was, so a follow reading only the
    ; rectangle is blind to a caret that really moved. EM_POSFROMCHAR answers with the character's
    ; client position; the index at end-of-text answers -1, so the caret there is placed after the
    ; last character, by the advance of the character before it. "" when it cannot be measured:
    ; nothing is guessed for a control that is not a plain Edit.
    static ControlCaretPos(hwnd, caret, cellH := 0) {
        if caret = "" || caret = -1
            return ""
        len := Win.SendMsg(hwnd, 0x000E)                     ; WM_GETTEXTLENGTH
        if len = ""
            return ""
        len := Integer(len)
        idx := caret
        if caret >= len {
            if len = 0
                return ""
            idx := len - 1
        }
        p := Win.SendMsg(hwnd, 0x00D6, idx)                  ; EM_POSFROMCHAR
        if p = ""
            return ""
        x := Integer(p) & 0xFFFF, y := (Integer(p) >> 16) & 0xFFFF
        if x = 0xFFFF && y = 0xFFFF
            return ""
        if caret >= len {
            ; the caret sits after the last character: add that character's advance, measured from
            ; the character before it on the same line. A line break ends the line, and there the
            ; caret stays on the last line rather than being invented one line further down.
            adv := 0
            if idx > 0 {
                p2 := Win.SendMsg(hwnd, 0x00D6, idx - 1)
                if p2 != "" {
                    x2 := Integer(p2) & 0xFFFF, y2 := (Integer(p2) >> 16) & 0xFFFF
                    if y2 = y && x2 < x
                        adv := x - x2
                }
            }
            x += adv
        }
        pt := Buffer(8, 0)
        ; EM_POSFROMCHAR answers with the top of the character's cell; the position the follow
        ; compares against is the bottom, so the same caret does not read as a move.
        NumPut("Int", x, pt, 0), NumPut("Int", y + cellH, pt, 4)
        if !DllCall("ClientToScreen", "Ptr", hwnd, "Ptr", pt)
            return ""
        return Map("x", NumGet(pt, 0, "Int"), "y", NumGet(pt, 4, "Int"), "src", "em")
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
