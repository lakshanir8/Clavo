#Requires AutoHotkey v2.0
; The engine: tracks typing, ranks notes, drives a presenter, pastes on accept.
; Pure logic lives in Matcher/Ranker/Store; this class owns the OS-facing state machine.

class Engine {
    __New(store, settings, presenter) {
        this.store := store
        this.cfg := settings
        this.ui := presenter
        this.chars := []            ; characters typed since the buffer was last reset
        this.items := []
        this.sel := 1
        this.visible := false
        this.paused := false
        this.fallbackResumeAt := 0   ; tick of a resume the input-hook fallback made, see HotkeyToggle
        this.pauseChord := Engine.ParseChord(settings["pauseHotkey"])   ; for the input hook fallback
        this.dismissed := false     ; Esc pressed: stay quiet until the buffer resets
        this.hwnd := 0
        this.busy := false
        this.lastError := ""
        this.lastPos := Map()
        this.settingsPath := ""
        this.repos := ObjBindMethod(this, "Reposition")
        this.focusHwnd := 0            ; focused control the popup was last loaded for
        this.focusTimerOn := false
        this.focusPoll := ObjBindMethod(this, "PollFocus")
        this.ai := ""                  ; AiClient, created lazily (ghost or action request in flight)
        this.keyValue := ""            ; the user's own API key, from Secret at startup; never logged
        this.dataDir := ""             ; set by the entry point; DataFolder() falls back to settingsPath
        this.act := ""                 ; action request in flight (Map) or ""
        this.undo := ""                ; last applied action, for UndoLast()
        this.hotkeysRegistered := []    ; action hotkeys we turned on, so a reload can turn them off
        this.aiGhostText := ""         ; current AI ghost ("" = none)
        this.aiCtx := ""               ; field/page context for the model (memory only, never logged)
        this.aiReqQ := ""              ; typed buffer the in-flight request was made for
        this.aiDebounce := ObjBindMethod(this, "AiFire")
        this.msaaFaulted := Map()      ; exe -> 1, so a broken app is named once, not per tick
        this.followFn := ObjBindMethod(this, "FollowCaret")
        this.followTimerOn := false    ; the caret-follow timer that runs while the popup is up
        this.caretRead := (*) => Win.CaretPos()   ; the read the follow uses; a test can stand in
        this.lastSrc := ""             ; which read produced the committed position
        this.lastSel := -1             ; the caret index the follow last saw, to catch a moved caret
        this.showing := false          ; a show is mid-flight (see Show/Hide: callbacks can run inside)
        this.hidePending := false      ; a hide that arrived while a show was mid-flight
        this.reshowPending := false, this.reshowQ := ""
        this.epoch := 0                ; bumped by Reset, so a slow focus read can tell it went stale
    }

    ; AI ghost mode: ghost focus mode fed by a local model instead of notes.
    AiMode() => this.cfg["focusMode"] = "ghost" && this.cfg["ghostSource"] = "ai"

    Query => this.Join(this.chars)

    Join(a) {
        s := ""
        for c in a
            s .= c
        return s
    }

    Log(ev) {
        if this.cfg["logFile"] != "" {
            line := Json.Stringify(ev, "", "") "`n"
            try this.LogWrite(line)
        }
        if this.cfg["headless"]
            Engine.Stdout(Json.Stringify(ev, "", ""))
    }

    ; The journal is read while it is written - the tests poll it every 50 ms - and a FileAppend
    ; opens the file without sharing, so an append can fail while a reader has it open, and the try
    ; around it swallows that failure. A lost line is not cosmetic: a missing "paused" is how a
    ; healthy engine was read as a silent one. The file is opened once, shared, and every line goes
    ; through that handle. What is established is that an append can fail silently and be swallowed;
    ; the exact collision that causes it is not pinned here, and this comment does not claim one.
    LogWrite(line) {
        h := this.LogHandle()
        if !h {
            try FileAppend(line, this.cfg["logFile"], "UTF-8-RAW")   ; last resort
            return
        }
        buf := Buffer(StrPut(line, "UTF-8") - 1, 0)
        StrPut(line, buf, "UTF-8")
        DllCall("WriteFile", "Ptr", h, "Ptr", buf, "UInt", buf.Size, "UInt*", &wrote := 0, "Ptr", 0)
    }

    LogHandle() {
        path := this.cfg["logFile"]
        if this.HasProp("logH") && this.logH && this.HasProp("logPath") && this.logPath = path
            return this.logH
        if this.HasProp("logH") && this.logH
            try DllCall("CloseHandle", "Ptr", this.logH)
        this.logH := 0
        ; GENERIC_WRITE, FILE_SHARE_READ|WRITE|DELETE, OPEN_ALWAYS
        h := DllCall("CreateFileW", "Str", path, "UInt", 0x40000000, "UInt", 7,
            "Ptr", 0, "UInt", 4, "UInt", 0, "Ptr", 0, "Ptr")
        if (h = -1 || !h)
            return 0
        DllCall("SetFilePointer", "Ptr", h, "Int", 0, "Ptr", 0, "UInt", 2)   ; append at the end
        this.logH := h, this.logPath := path
        return h
    }

    ; Unbuffered write straight to the stdout handle: every event reaches the UI at once.
    static Stdout(line) {
        static h := DllCall("GetStdHandle", "Int", -11, "Ptr")
        data := line "`n"
        n := StrPut(data, "UTF-8") - 1
        buf := Buffer(n)
        StrPut(data, buf, "UTF-8")
        DllCall("WriteFile", "Ptr", h, "Ptr", buf, "UInt", n, "UInt*", &written := 0, "Ptr", 0)
    }

    ; ---- input events -------------------------------------------------
    OnChar(c) {
        if this.busy || this.paused
            return
        if Ord(c) < 32 || Ord(c) = 127
            return this.Reset()
        ctx := Win.ActiveCtx()
        if ctx["hwnd"] != this.hwnd {
            this.Reset()
            this.hwnd := ctx["hwnd"]
        }
        if this.chars.Length >= 64
            this.chars.RemoveAt(1)
        this.chars.Push(c)
        this.Refresh(ctx)
    }

    OnBackspace() {
        if this.busy || this.paused
            return
        if this.chars.Length {
            this.chars.Pop()
            this.Refresh()
        }
    }

    Reset() {
        this.epoch++                 ; a focus read that started before this is now stale
        this.chars := []
        this.dismissed := false
        if this.ai && !IsObject(this.act)   ; a keystroke does not cancel an action the user asked for
            this.ai.Cancel()
        this.Hide()
    }

    DataFolder() {
        if this.dataDir != ""
            return this.dataDir
        if this.settingsPath != ""
            return RegExReplace(this.settingsPath, "\\[^\\]+$")
        return A_AppData "\PromptPocket"
    }

    ; ---- focus watch (typing bar / search bar detection) --------------------
    ; Started by the entry point, never inside unit tests.
    StartFocusWatch() {
        if this.focusTimerOn
            return
        if this.cfg["focusMode"] = "popup" || this.cfg["focusMode"] = "ghost" {
            SetTimer(this.focusPoll, 200)
            this.focusTimerOn := true
        }
        ; One line saying what will run the MSAA probe, or why nothing will. Without it a build
        ; that cannot find its interpreter looks exactly like an app with no text fields.
        it := Focus.ResolveInterpreter()
        if it["ok"]
            this.Log(Map("event", "msaa-probe", "exe", it["exe"], "script", Focus.ProbePath()))
        else
            this.Log(Map("event", "msaa-off", "why", it["why"], "note", "focus detection is Win32 classes only"))
    }

    StopFocusWatch() {
        if this.focusTimerOn {
            SetTimer(this.focusPoll, 0)
            this.focusTimerOn := false
        }
    }

    ; Every 200 ms: has keyboard focus moved to another control? On a new editable
    ; text field (any app), load the popup with top notes or an inline ghost, per
    ; focusMode. Password and read-only fields, excluded apps and our own shell are skipped.
    PollFocus() {
        if this.paused || this.busy
            return
        ; Detect can take a few hundred milliseconds (it starts the MSAA probe), and a keystroke
        ; can arrive and reset the engine while it runs. If that happened, this detection describes
        ; a moment that is gone: leave the popup alone rather than hide a fresh one.
        ep := this.epoch
        det := Focus.Detect()
        if this.epoch != ep
            return
        id := det ? det["hwnd"] : 0
        if id = this.focusHwnd
            return
        this.focusHwnd := id
        this.Reset()                 ; leaving a field clears the buffer and any popup
        if !det
            return
        ; MSAA, out of process, answered "I could not look" - the app's accessible object faults.
        ; Say so once for that app and keep running: detection degrades, the engine does not die.
        if det.Has("src") && (det["src"] = "msaa-fault" || det["src"] = "msaa-blocked")
            return this.MsaaFault(det)
        ctx := Win.ActiveCtx()
        if det["kind"] != "edit"
            return this.Log(Map("event", "focus-skip", "reason", det["kind"], "exe", ctx["exe"]))
        if StrLower(ctx["exe"]) = "clavo.exe"
            return this.Log(Map("event", "focus-skip", "reason", "self"))
        if Win.IsExcluded(ctx, this.cfg["excludeApps"])
            return this.Log(Map("event", "focus-skip", "reason", "excluded", "exe", ctx["exe"]))
        if this.cfg["skipPasswordFields"] && Win.IsPasswordField()
            return this.Log(Map("event", "focus-skip", "reason", "password", "exe", ctx["exe"]))
        this.Log(Map("event", "focus", "exe", ctx["exe"], "src", det["src"], "mode", this.cfg["focusMode"]))
        if this.AiMode() {
            ; context for the model = current field text; password/readonly/excluded already refused above
            try {
                this.aiCtx := Focus.FieldText(det["hwnd"], this.cfg["aiContextChars"])
                this.aiGhostText := ""
                this.Log(Map("event", "ai-context", "chars", StrLen(this.aiCtx)))   ; length only, never the text
            } catch as e {
                this.Log(Map("event", "ai-error", "message", "context: " e.Message))
            }
        } else {
            this.Browse(ctx)
        }
    }

    ; One line the first time an app's accessible object faults a probe; after that the app is
    ; never probed again. Without the once-per-app rule a broken app would write a line every
    ; tick, and the journal is the thing people read to find out what happened.
    MsaaFault(det) {
        exe := ""
        try exe := WinGetProcessName(det["hwnd"])
        if exe = ""
            exe := "?"
        key := StrLower(exe)
        if this.msaaFaulted.Has(key)
            return
        this.msaaFaulted[key] := 1
        ; A probe that died means this app's accessible object is broken: stop asking it. A probe
        ; that only hung is a slow app, and Focus asks again in a while.
        why := det.Has("why") ? det["why"] : "blocked"
        if why != "the probe hung"
            Focus.BlockMsaa(exe)
        this.Log(Map("event", "msaa-fault", "exe", exe,
            "why", why,
            "note", "no MSAA for this app from now on; the engine keeps running"))
    }

    ; Empty-query load on field focus: top notes by usage (Ranker treats "" as browse).
    Browse(ctx) {
        try items := Ranker.Rank(this.store, "", ctx, this.cfg["maxResults"])
        catch as e {
            this.lastError := e.Message
            this.Log(Map("event", "error", "message", e.Message))
            return
        }
        if items.Length = 0
            return
        this.items := items
        this.sel := 1
        this.Show("")
    }

    ; Inline ghost text for the selected item: the rest of the note after the typed
    ; prefix, or the whole first line when nothing/else is typed. "" = no ghost.
    GhostText(q) {
        if this.items.Length = 0
            return ""
        t := this.items[this.sel]["text"]
        g := (q != "" && StrLower(SubStr(t, 1, StrLen(q))) = StrLower(q)) ? SubStr(t, StrLen(q) + 1) : t
        g := StrReplace(StrReplace(g, "`r", ""), "`n", " ⏎ ")
        return StrLen(g) > 60 ? SubStr(g, 1, 59) "…" : g
    }

    SyncGhost() {
        if this.AiMode()
            return                          ; the AI ghost is owned by AiDone/ShowAiGhost
        if this.ui.HasOwnProp("ghost")
            this.ui.ghost := this.cfg["focusMode"] = "ghost" ? this.GhostText(this.TriggerQuery()) : ""
    }

    ; ---- AI ghost -----------------------------------------------------
    ; Debounce elapsed: ask the local model for a continuation. Logs lengths only.
    AiFire() {
        if !this.AiMode() || this.paused || this.dismissed
            return
        if IsObject(this.act)                     ; an action the user asked for owns the model
            return
        q := this.Query
        if StrLen(q) < this.cfg["minChars"]
            return
        if this.cfg["skipPasswordFields"] && Win.IsPasswordField()
            return
        ctx := Win.ActiveCtx()
        if Win.IsExcluded(ctx, this.cfg["excludeApps"])
            return
        try {
            if !this.ai
                this.ai := AiClient(this.cfg, ObjBindMethod(this, "AiDone"))
            route := Model.Route(this.cfg, this.keyValue)
            this.aiReqQ := q
            this.ai.Request(Map("kind", "ghost", "route", route,
                "messages", Model.GhostMessages(this.aiCtx, q, this.cfg["aiMaxWords"]),
                "opts", Map("maxWords", this.cfg["aiMaxWords"])))
            ev := Map("event", "ai-request", "chars", StrLen(q), "ctxChars", StrLen(this.aiCtx), "route", route["route"])
            if route["ok"]
                ev["api"] := route["api"]
            else
                ev["why"] := route["why"]
            this.Log(ev)
        } catch as e {
            this.Log(Map("event", "ai-error", "message", "fire: " e.Message))
        }
    }

    ; Completion arrived (text "" = failed/slow: stay silent, notes ghost is unaffected).
    AiDone(id, text, ms, tps, info := 0) {
        if !this.ai || id != this.ai.reqId || this.paused || this.dismissed
            return
        if IsObject(this.act) && this.act["id"] = id
            return this.ActionDone(id, text, ms, tps, info)
        if IsObject(info) && !info["ok"]
            return this.Log(Map("event", "ai-error", "message", info["error"], "ms", ms, "route", info["route"]))
        if this.Query != this.aiReqQ            ; typed on while the model worked; the newer request owns the ghost
            return
        try {
            g := AiGhost.CleanCompletion(text, this.cfg["aiMaxWords"])
            if g = "" {
                why := this.ai.lastError != "" ? this.ai.lastError : "no completion"
                return this.Log(Map("event", "ai-error", "message", why, "ms", ms))
            }
            this.aiGhostText := AiGhost.JoinTyped(this.Query, g)
            this.ShowAiGhost(ms, tps)
        } catch as e {
            this.Log(Map("event", "ai-error", "message", "done: " e.Message))
        }
    }

    ShowAiGhost(ms := 0, tps := 0) {
        pos := Win.CaretPos()
        this.visible := true
        if this.ui.HasOwnProp("ghost")
            this.ui.ghost := this.aiGhostText
        this.ui.Render([], 1, pos["x"], pos["y"])
        this.Log(Map("event", "ai-ghost", "ms", ms, "tps", Round(tps, 1), "len", StrLen(this.aiGhostText),
            "caretX", pos["x"], "caretY", pos["y"]))
    }

    ; ---- action hotkeys ------------------------------------------------
    ; One global hotkey per action plus undo, registered at start and again on a settings
    ; reload (old keys are turned off first). A key that Windows refuses is logged, not fatal.
    static ActionHotkeyKeys() => Map("rewrite", "actionRewrite", "expand", "actionExpand", "shorten", "actionShorten", "fill", "actionFill")

    RegisterActionHotkeys() {
        ; A change to the registration set is journalled, both ends of it: turning keys off and on
        ; leaves a window where a chord is not registered, and a run that loses a press has to be
        ; able to see whether it landed in one.
        if this.hotkeysRegistered.Length
            this.Log(Map("event", "action-hotkeys-off", "count", this.hotkeysRegistered.Length,
                "keys", Engine.JoinKeys(this.hotkeysRegistered)))
        for k in this.hotkeysRegistered
            try Hotkey(k, "Off")
        this.hotkeysRegistered := []
        if !this.cfg["actionsEnabled"]
            return
        for name, setting in Engine.ActionHotkeyKeys() {
            key := Trim(String(this.cfg[setting]))
            if key = ""
                continue
            try {
                Hotkey(key, ObjBindMethod(this, "RunActionHotkey", name))
                this.hotkeysRegistered.Push(key)
            } catch as e {
                this.Log(Map("event", "error", "message", "bad hotkey '" key "' for " name ": " e.Message))
            }
        }
        key := Trim(String(this.cfg["actionUndo"]))
        if key != "" {
            try {
                Hotkey(key, ObjBindMethod(this, "UndoHotkey"))
                this.hotkeysRegistered.Push(key)
            } catch as e {
                this.Log(Map("event", "error", "message", "bad hotkey '" key "' for undo: " e.Message))
            }
        }
        ; One line saying what was registered. Without it, "the hotkey did nothing" cannot be told
        ; apart from "the hotkey was never registered", and that ambiguity has cost a run.
        this.Log(Map("event", "action-hotkeys", "enabled", this.cfg["actionsEnabled"],
            "count", this.hotkeysRegistered.Length, "keys", Engine.JoinKeys(this.hotkeysRegistered)))
    }

    static JoinKeys(keys) {
        out := ""
        for k in keys
            out .= (out = "" ? "" : " ") . k
        return out
    }

    ; Hotkey handlers. A hotkey callback is called with the hotkey's own name as its first
    ; argument, and a closure over a for-loop variable does not carry the loop's value into the
    ; call: that combination killed the engine on the first press, twice, in two different ways.
    ; These take the bound value and swallow the rest.
    RunActionHotkey(name, *) {
        this.RunAction(name)
    }

    UndoHotkey(*) {
        this.UndoLast()
    }

    ; ---- in-place actions ----------------------------------------------
    ; The model changes what is already on screen: the selection (rewrite, shorten, fill) or
    ; the text at the caret (expand). Trust gates run first, so nothing is read from a field
    ; we would not suggest in, and nothing is pasted into a window the user has left.
    RunAction(name, instruction := "") {
        ; A press that arrives always leaves a line, before any gate. Without it, "the press never
        ; reached the engine" and "a gate refused without journalling" are the same log - and a
        ; read-only field on the runner produced exactly that ambiguity, with nothing after it.
        ctx := Win.ActiveCtx()
        this.Log(Map("event", "action-press", "name", name, "exe", ctx["exe"], "hwnd", ctx["hwnd"]))
        if !this.cfg["actionsEnabled"]
            return this.ActionRefuse(name, "disabled")
        if this.paused
            return this.ActionRefuse(name, "paused")
        spec := ""
        try spec := Actions.Spec(name)
        catch
            return this.ActionRefuse(name, "unknown")
        if this.busy
            return this.ActionRefuse(name, "busy")
        if this.cfg["skipPasswordFields"] && Win.IsPasswordField()
            return this.ActionRefuse(name, "password")
        ; Read-only sits at the same gate as password, through the same primitive: this is the
        ; gate that fires. Focus.Detect stays below as a second net for fields it can classify
        ; but ControlGetFocus cannot (a browser's read-only element).
        if this.cfg["skipPasswordFields"] && Win.IsReadOnlyField()
            return this.ActionRefuse(name, "readonly")
        if StrLower(ctx["exe"]) = "clavo.exe"
            return this.ActionRefuse(name, "self")
        if Win.IsExcluded(ctx, this.cfg["excludeApps"])
            return this.ActionRefuse(name, "excluded")
        det := Focus.Detect()
        if IsObject(det) && (det["kind"] = "password" || det["kind"] = "readonly")
            return this.ActionRefuse(name, det["kind"])
        route := Model.Route(this.cfg, this.keyValue)
        if !route["ok"]
            return this.ActionRefuse(name, "no-route", route["why"])
        Win.WaitModifiersUp()          ; the chord that fired this is still held for a moment
        t0 := A_TickCount
        sel := this.ReadSelection()
        text := sel["text"]
        src := sel["src"]
        readMs := A_TickCount - t0
        if src = "none" && spec["needs"] = "selection"
            return this.ActionRefuse(name, "needs-selection")
        if src = "none" && spec["name"] = "fill" && Trim(String(instruction)) = "" && Trim(ctx["title"]) = ""
            return this.ActionRefuse(name, "needs-instruction")
        if StrLen(text) > this.cfg["actionMaxChars"]
            return this.ActionRefuse(name, "too-long", "", StrLen(text))
        if !this.ai
            this.ai := AiClient(this.cfg, ObjBindMethod(this, "AiDone"))
        msgs := Actions.Messages(spec, text, Map("exe", ctx["exe"], "title", ctx["title"], "instruction", instruction))
        id := this.ai.Request(Map("kind", "action", "route", route, "messages", msgs,
            "opts", Map("maxTokens", Actions.MaxTokens(spec, text), "multiline", spec["multiline"])))
        this.act := Map("id", id, "name", name, "spec", spec, "text", text, "src", src,
            "hwnd", ctx["hwnd"], "exe", ctx["exe"], "readMs", readMs, "t0", t0)
        pos := Win.CaretPos()          ; so the surface can put a "working" note next to the caret
        this.Log(Map("event", "action-request", "name", name, "route", route["route"], "api", route["api"],
            "src", src, "inChars", StrLen(text), "readMs", readMs, "caretX", pos["x"], "caretY", pos["y"]))
        return true
    }

    ActionRefuse(name, reason, detail := "", chars := "") {
        ev := Map("event", "action-refused", "name", name, "reason", reason)
        if detail != ""
            ev["detail"] := detail
        if chars != ""
            ev["inChars"] := chars
        this.Log(ev)
        return false
    }

    ; The reply arrived: apply it, or say why not. Never pastes into another window, never
    ; overwrites something the user typed while the model was working.
    ActionDone(id, text, ms, tps, info) {
        act := this.act
        this.act := ""
        if !IsObject(act)
            return
        name := act["name"]
        spec := act["spec"]
        if IsObject(info) && !info["ok"]
            return this.Log(Map("event", "action-error", "name", name, "message", info["error"], "ms", ms))
        out := Actions.Clean(text, spec)
        if out = ""
            return this.Log(Map("event", "action-error", "name", name, "message", "empty reply", "ms", ms))
        if Win.ActiveCtx()["hwnd"] != act["hwnd"]
            return this.Log(Map("event", "action-error", "name", name, "message", "focus changed, nothing pasted", "ms", ms, "outChars", StrLen(out)))
        if this.chars.Length
            return this.Log(Map("event", "action-error", "name", name, "message", "typed during the request, nothing pasted", "ms", ms, "outChars", StrLen(out)))
        plan := Actions.Apply(spec, act["src"], act["text"], out)
        applyAt := A_TickCount
        this.busy := true
        ok := Win.PasteText(plan["text"], plan["erase"], this.cfg["clipboardRestoreMs"])
        SetTimer(() => (this.busy := false), -120)
        applyMs := A_TickCount - applyAt
        if !ok
            return this.Log(Map("event", "action-error", "name", name, "message", "clipboard unavailable", "ms", ms))
        this.undo := Map("original", act["text"], "applied", plan["text"], "hwnd", act["hwnd"], "exe", act["exe"],
            "src", act["src"], "name", name, "ts", A_TickCount)
        this.chars := []
        this.dismissed := false
        ev := Map("event", "action", "name", name, "ok", 1, "src", act["src"],
            "inChars", StrLen(act["text"]), "outChars", StrLen(plan["text"]),
            "readMs", act["readMs"], "modelMs", ms, "applyMs", applyMs, "ms", A_TickCount - act["t0"], "undo", 1)
        if IsObject(info) {
            ev["route"] := info["route"]
            ev["api"] := info["api"]
        }
        this.Log(ev)
    }

    ; The user's selection, read with ^c and the clipboard handed straight back.
    ; Only on an explicit hotkey or command, never on a keystroke.
    ReadSelection(timeout := 0.4) {
        prev := ClipboardAll()
        A_Clipboard := ""
        Send("^c")
        got := ClipWait(timeout, 1)
        text := got ? A_Clipboard : ""
        A_Clipboard := prev
        return Map("text", text, "src", text = "" ? "none" : "selection")
    }

    ; Put back what was there before the last action. The app's own undo restores exactly,
    ; formatting included; it is refused when the user has typed since (that undo would hit
    ; their typing instead) or moved to another window.
    UndoLast() {
        if !IsObject(this.undo)
            return this.Log(Map("event", "undo", "ok", 0, "reason", "nothing"))
        u := this.undo
        this.undo := ""
        if A_TickCount - u["ts"] > 60000
            return this.Log(Map("event", "undo", "ok", 0, "reason", "expired"))
        if Win.ActiveCtx()["hwnd"] != u["hwnd"]
            return this.Log(Map("event", "undo", "ok", 0, "reason", "focus-changed"))
        if this.chars.Length
            return this.Log(Map("event", "undo", "ok", 0, "reason", "typed-since"))
        this.busy := true
        Win.WaitModifiersUp()
        Send("^z")
        SetTimer(() => (this.busy := false), -120)
        this.Log(Map("event", "undo", "ok", 1, "how", "ctrl-z", "name", u["name"]))
    }

    ; What the model layer is set to, for a settings UI. Never includes the key.
    ModelStatus() {
        route := Model.Route(this.cfg, this.keyValue)
        st := Secret.Status(this.DataFolder())
        ev := Map("event", "model-status", "route", route["route"], "ok", route["ok"],
            "keyPresent", st["present"], "keyBytes", st["bytes"], "actions", Actions.List(), "pollMs", this.cfg["aiPollMs"])
        if route["ok"] {
            ev["api"] := route["api"]
            ev["base"] := route["base"]
            ev["model"] := route["model"]
        } else
            ev["why"] := route["why"]
        this.Log(ev)
    }

    SetKey(key) {
        try {
            n := Secret.Set(this.DataFolder(), key)
            this.keyValue := Secret.Get(this.DataFolder())
            this.ai := ""
            this.Log(Map("event", "key-set", "ok", 1, "bytes", n))
        } catch as e {
            this.Log(Map("event", "key-set", "ok", 0, "error", e.Message))
        }
    }

    ClearKey() {
        ok := Secret.Clear(this.DataFolder())
        this.keyValue := ""
        this.ai := ""
        this.Log(Map("event", "key-cleared", "ok", ok ? 1 : 0))
    }

    ; ---- core ---------------------------------------------------------
    TriggerQuery() {
        q := this.Query
        if this.cfg["triggerMode"] = "prefix" {
            p := this.cfg["triggerPrefix"]
            pos := InStr(q, p, , -1)
            if !pos
                return ""
            q := SubStr(q, pos + StrLen(p))
        }
        return q
    }

    Refresh(ctx := "") {
        if this.dismissed || this.paused
            return this.Hide()
        q := this.TriggerQuery()
        if StrLen(q) < this.cfg["minChars"]
            return this.Hide()
        if !IsObject(ctx)
            ctx := Win.ActiveCtx()
        if Win.IsExcluded(ctx, this.cfg["excludeApps"])
            return this.Hide()
        if this.cfg["skipPasswordFields"] && Win.IsPasswordField()
            return this.Hide()
        if this.AiMode() {
            if this.aiGhostText != "" {            ; typed past the old ghost: clear it while the next request runs
                this.aiGhostText := ""
                if this.ui.HasOwnProp("ghost")
                    this.ui.ghost := ""
                this.ui.Hide()
                this.visible := false
            }
            SetTimer(this.aiDebounce, -this.cfg["aiDebounceMs"])   ; ask the model after the typing pause
            return
        }
        try {
            this.items := Ranker.Rank(this.store, q, ctx, this.cfg["maxResults"])
        } catch as e {
            this.lastError := e.Message
            this.Log(Map("event", "error", "message", e.Message))
            return this.Hide()
        }
        if this.items.Length = 0
            return this.Hide()
        this.sel := Min(this.sel, this.items.Length)
        if !this.visible
            this.sel := 1
        this.Show(q)
    }

    Show(q) {
        ; A timer or an input-hook callback can run inside the presenter (a stdout write, a
        ; SendMessage to the shell, anything that pumps), and that callback can hide the popup or
        ; ask for a new show. Run 77 died here: the intent line read this.items[1], a hide emptied
        ; the list while the presenter drew, and the show line read index 1 of nothing. So this
        ; works on locals taken once, a hide that lands mid-show is applied at the end instead of
        ; pulling the list out from under it, and a show that lands mid-show runs after this one.
        if this.items.Length = 0
            return
        if this.showing {
            this.reshowPending := true, this.reshowQ := q
            return
        }
        items := this.items
        sel := this.sel
        this.showing := true
        try {
            this.ShowNow(q, items, sel)
        } finally {
            this.showing := false
            if this.hidePending {
                this.hidePending := false
                this.Hide()
            } else if this.reshowPending {
                this.reshowPending := false
                q2 := this.reshowQ
                this.reshowQ := ""
                this.Show(q2)
            }
        }
    }

    ; The body of Show, on the items and selection it was given. Never reads this.items again.
    ShowNow(q, items, sel) {
        pos := Win.CaretPos()
        this.visible := true
        if this.ui.HasOwnProp("query")
            this.ui.query := q
        this.SyncGhost()
        this.lastPos := pos
        ; Journalled before the presenter runs. In headless mode the presenter's first act is a
        ; write to the shell's stdout pipe, and a write that blocks takes the whole engine thread
        ; with it: no timers, no hook callbacks, no further log lines. That is exactly how a run
        ; can sit with one "ready" line and no "show" even though the store matched, so the
        ; decision to show is recorded before anything that can block.
        this.Log(Map("event", "show-intent", "query", q, "top", items[1]["id"], "count", items.Length,
            "caretX", pos["x"], "caretY", pos["y"], "caretSrc", pos["src"]))
        ; A presenter call that never returns hangs the engine with it - no timers, no journal, no
        ; refusal, nothing. It cannot be interrupted, but it can be measured and its failure can be
        ; recorded instead of killing the run silently.
        tRender := A_TickCount
        try this.ui.Render(items, sel, pos["x"], pos["y"])
        catch as e
            this.Log(Map("event", "presenter-error", "where", "show", "message", e.Message))
        rms := A_TickCount - tRender
        if rms > 250
            this.Log(Map("event", "presenter-slow", "where", "show", "ms", rms))
        SetTimer(this.repos, -50)
        ; The reposition above only covers a caret that moves within 50 ms of the keystroke. A caret
        ; the app moves later - an arrow key inside a multi-line field, a re-wrap, an autocomplete -
        ; used to leave the popup where it was, so it follows the caret on its own timer while it is
        ; up, and the timer stops in Hide().
        if !this.followTimerOn {
            SetTimer(this.followFn, Engine.FollowMs)
            this.followTimerOn := true
        }
        ev := Map("event", "show", "query", q, "selected", sel, "top", items[1]["id"], "count", items.Length,
            "caretX", pos["x"], "caretY", pos["y"], "caretSrc", pos["src"])
        if q = ""
            ev["browse"] := 1
        if this.ui.HasOwnProp("ghost") && this.ui.ghost != ""
            ev["ghost"] := this.ui.ghost
        if this.ui.HasOwnProp("rect") && IsObject(this.ui.rect) {
            r := this.ui.rect
            ev["popX"] := r["x"], ev["popY"] := r["y"], ev["popW"] := r["w"], ev["popH"] := r["h"]
            ; caret line is assumed ~22px tall ending at caretY; overlap = popup rectangle covers any of it
            top := pos["y"] - 22
            ev["overlap"] := (r["x"] <= pos["x"] && pos["x"] <= r["x"] + r["w"] && r["y"] < pos["y"] && r["y"] + r["h"] > top) ? 1 : 0
        }
        this.Log(ev)
    }

    ; The target app moves its caret a few ms AFTER the key arrives, so the first read is stale.
    ; Re-read shortly afterwards and move the popup (and tell the UI) if the caret moved.
    ; While the popup is visible: follow the caret on its own timer, independent of any show.
    ; 150 ms keeps the popup within a glance of the caret - a lag people notice is nearer 200 ms -
    ; and costs about seven reads a second of GetGUIThreadInfo, with a redraw only when the caret
    ; actually moved. Stops when the popup hides.
    static FollowMs := 150
    FollowCaret() {
        if this.paused || !this.visible {
            SetTimer(this.followFn, 0)
            this.followTimerOn := false
            return
        }
        this.Reposition(true)
    }

    Reposition(guarded := false) {
        if !this.visible || this.items.Length = 0
            return
        items := this.items, sel := this.sel
        pos := this.caretRead.Call()
        ; The thread's caret rectangle does not move for every caret move: a control that moves its
        ; own selection - a key posted to it, a programmatic edit - leaves it where it was, and a
        ; follow reading only the rectangle sits still on a caret that really moved. One EM_GETSEL
        ; per tick is cheap; only a selection that changed pays for the position measurement, and
        ; the measured position is exact, not a fallback.
        sel2 := Win.CaretSel(this.focusHwnd)
        idx := sel2 = "" ? "" : (sel2 >> 16) & 0xFFFF
        moved := !this.lastPos.Has("x") || pos["x"] != this.lastPos["x"] || pos["y"] != this.lastPos["y"]
        ; A position the control measured is the newer truth, and the rectangle can stay where it
        ; was while the control moved its caret. So after an em commit the next tick would read the
        ; stale rectangle, call it a move, and drag the popup back to where it started - two
        ; positions for one caret, ending on the wrong one. While the selection has not changed
        ; since that commit, a contradicting rectangle is stale and is not a move.
        if moved && pos["src"] != "em" && this.lastSrc = "em" && sel2 != "" && sel2 = this.lastSel
            moved := false
        if guarded && !moved && sel2 != "" && sel2 != this.lastSel {
            p2 := Win.ControlCaretPos(this.focusHwnd, idx, pos.Has("h") ? pos["h"] : 0)
            if IsObject(p2) && (p2["x"] != pos["x"] || p2["y"] != pos["y"])
                pos := p2, moved := true
        }
        if sel2 != ""
            this.lastSel := sel2
        ; A read that found no caret ("none"), or that fell back to the focused control's corner
        ; ("focus"), is not a caret position: keep the popup where it is rather than move it
        ; somewhere wrong. The follow timer insists on this; the 50 ms reposition after a show
        ; keeps its old behaviour so a show is never left without a position.
        ; Silent by design: a fallback is not a caret, so the popup stays put. Silence is also how a
        ; run came to blame the follow timer for a session with no caret, so each reason is written
        ; once and then left alone - once per distinct reason, not once per tick, so a long session
        ; cannot flood the journal.
        if guarded && pos["src"] != "gti" && pos["src"] != "caretgetpos" && pos["src"] != "em" {
            this.SkipCaret("src:" pos["src"], pos)
            return
        }
        if !moved {
            if guarded
                this.SkipCaret("same:" pos["src"], pos)
            return
        }
        this.lastPos := pos
        this.lastSrc := pos["src"]
        tRender := A_TickCount
        try this.ui.Render(items, sel, pos["x"], pos["y"])
        catch as e
            this.Log(Map("event", "presenter-error", "where", "caret", "message", e.Message))
        if A_TickCount - tRender > 250
            this.Log(Map("event", "presenter-slow", "where", "caret", "ms", A_TickCount - tRender))
        ev := Map("event", "caret", "caretX", pos["x"], "caretY", pos["y"], "caretSrc", pos["src"],
            "from", guarded ? "follow" : "show")
        if this.ui.HasOwnProp("rect") && IsObject(this.ui.rect) {
            r := this.ui.rect
            ev["popX"] := r["x"], ev["popY"] := r["y"]
        }
        this.Log(ev)
    }

    ; The follow's reasons for doing nothing, each written once per distinct reason.
    SkipCaret(reason, pos) {
        if this.HasProp("caretSkip") && this.caretSkip = reason
            return
        this.caretSkip := reason
        this.Log(Map("event", "caret-skip", "reason", reason, "caretSrc", pos["src"],
            "caretX", pos["x"], "caretY", pos["y"]))
    }

    Hide() {
        if this.showing {          ; let the show finish, then hide: see the note on Show
            this.hidePending := true
            return
        }
        this.aiGhostText := ""
        if this.ui.HasOwnProp("ghost")
            this.ui.ghost := ""
        if !this.visible
            return
        this.visible := false
        if this.followTimerOn {
            SetTimer(this.followFn, 0)
            this.followTimerOn := false
        }
        this.items := []
        this.sel := 1
        this.Log(Map("event", "hide-intent"))      ; same reason as show-intent
        this.ui.Hide()
        this.Log(Map("event", "hide", "visible", 0))
    }

    Move(d) {
        if !this.visible || this.items.Length = 0
            return
        items := this.items
        n := items.Length
        this.sel := Mod(this.sel - 1 + d + n, n) + 1
        sel := this.sel
        pos := Win.CaretPos()
        this.SyncGhost()
        tRender := A_TickCount
        try this.ui.Render(items, sel, pos["x"], pos["y"])
        catch as e
            this.Log(Map("event", "presenter-error", "where", "select", "message", e.Message))
        if A_TickCount - tRender > 250
            this.Log(Map("event", "presenter-slow", "where", "select", "ms", A_TickCount - tRender))
        ; The render can run a callback that hides the popup; the selection was taken above, so the
        ; line below describes what was drawn rather than whatever is there now.
        this.Log(Map("event", "select", "selected", sel, "id", sel <= items.Length ? items[sel]["id"] : ""))
    }

    SelectIndex(i) {
        if this.visible && i >= 1 && i <= this.items.Length {
            this.sel := i
            pos := Win.CaretPos()
            this.SyncGhost()
            this.ui.Render(this.items, this.sel, pos["x"], pos["y"])
        }
    }

    Dismiss() {
        this.dismissed := true
        if IsObject(this.act) {          ; Esc drops an action the user asked for
            this.act := ""
            if this.ai
                this.ai.Cancel()
        }
        this.Hide()
        this.Log(Map("event", "dismiss"))
    }

    Accept(id := "") {
        if !this.visible
            return false
        if this.AiMode() {
            if this.aiGhostText = ""
                return false
            txt := this.Query this.aiGhostText
            erase := this.chars.Length
            this.busy := true
            this.Hide()
            ok := Win.PasteText(txt, erase, this.cfg["clipboardRestoreMs"])
            this.chars := []
            this.dismissed := false
            SetTimer(() => (this.busy := false), -120)
            if ok
                this.Log(Map("event", "paste", "id", "ai", "erased", erase))
            else
                this.Log(Map("event", "error", "message", "clipboard unavailable"))
            return ok
        }
        it := id = "" ? this.items[this.sel] : ""
        if id != ""
            for x in this.items
                if x["id"] = id
                    it := x
        if !IsObject(it)
            return false
        ; with a prefix trigger the prefix is erased too
        erase := this.chars.Length
        this.busy := true
        this.Hide()
        ok := Win.PasteText(it["text"], erase, this.cfg["clipboardRestoreMs"])
        this.chars := []
        this.dismissed := false
        SetTimer(() => (this.busy := false), -120)
        if ok {
            try this.store.Record(it["id"])
            this.Log(Map("event", "paste", "id", it["id"], "erased", erase))
        } else
            this.Log(Map("event", "error", "message", "clipboard unavailable"))
        return ok
    }

    SetPaused(p) {
        this.paused := p ? true : false
        ; Journalled before anything else runs. The log write is the record that the user has a way
        ; back: if the popup work below ever blocks or throws, the pause must still be visible.
        this.Log(Map("event", this.paused ? "paused" : "resumed"))
        ; What a pause means, stated here because it is a promise to the person using it: pausing
        ; does not turn the action hotkeys off. They stay registered and pressing one is refused
        ; with a line - "reason":"paused" - because silence is the one answer a person cannot read:
        ; they cannot tell "it is paused" from "it is broken and ignoring me".
        ; Nothing is re-registered here on purpose: turning the hotkeys off and on again from
        ; inside this callback left them deaf in testing, which is the very silence this promise
        ; rules out. What pause does stop is the popup's own work - the caret-follow timer and the
        ; window - so a paused engine runs no timers of its own while it waits for a refusal.
        if this.paused && this.followTimerOn {
            SetTimer(this.followFn, 0)
            this.followTimerOn := false
        }
        this.Reset()
    }

    ; One entry point for every route that toggles pause: the registered hotkey, the input hook
    ; fallback and the tray.
    TogglePause() {
        this.SetPaused(!this.paused)
    }

    ; The fallback's decision, kept here so it can be tested without a desktop: resume only if the
    ; engine is still paused, which is what makes it safe to fire after the hotkey has had its go.
    ResumeIfStillPaused() {
        if !this.paused
            return
        this.SetPaused(false)
        this.fallbackResumeAt := A_TickCount
    }

    ; The registered hotkey's route. One press is answered by one route; if the fallback got there
    ; first, the same press arriving late must be consumed, not turned into a fresh pause: that is
    ; the trap this whole change exists to remove, coming in through the back door. The window is
    ; only open after a fallback resume, so an ordinary quick press is never swallowed.
    HotkeyToggle() {
        if this.fallbackResumeAt && A_TickCount - this.fallbackResumeAt < 400 {
            this.fallbackResumeAt := 0
            return
        }
        this.TogglePause()
    }

    ; Parses a hotkey chord such as "^!p" into the virtual key and the modifiers it needs, so the
    ; input hook can recognise the same chord when the registered hotkey does not fire.
    ; Returns "" for anything it cannot read, and the caller then has no fallback route.
    static ParseChord(chord) {
        s := Trim(String(chord))
        if s = ""
            return ""
        ctrl := false, alt := false, shift := false, win := false
        while s != "" && InStr("^!+#$~*", SubStr(s, 1, 1)) {
            c := SubStr(s, 1, 1)
            if c = "^"
                ctrl := true
            else if c = "!"
                alt := true
            else if c = "+"
                shift := true
            else if c = "#"
                win := true
            s := SubStr(s, 2)
        }
        if s = ""
            return ""
        vk := 0
        try vk := GetKeyVK(s)
        if !vk
            return ""
        return Map("vk", vk, "ctrl", ctrl, "alt", alt, "shift", shift, "win", win)
    }

    ; Re-reads settings.json and applies the keys that can change while running.
    ; Theme and the popup row count of the native popup are fixed at start (headless UIs own their theme).
    ReloadSettings() {
        if this.settingsPath = ""
            return
        Settings.loadError := ""
        new := Settings.Load(this.settingsPath)
        if Settings.loadError != "" {
            this.Log(Map("event", "error", "message", "settings.json ignored, kept current settings: " Settings.loadError))
            return
        }
        for k in ["theme", "minChars", "maxResults", "triggerMode", "triggerPrefix", "excludeApps", "skipPasswordFields", "clipboardRestoreMs", "focusMode",
            "ghostSource", "aiEndpoint", "aiMaxWords", "aiDebounceMs", "aiTimeoutMs", "aiContextChars",
            "modelRoute", "localApi", "localModel", "keyApi", "keyBase", "keyModel", "aiPollMs",
            "actionsEnabled", "actionRewrite", "actionExpand", "actionShorten", "actionFill", "actionUndo", "actionMaxChars"]
            this.cfg[k] := new[k]
        this.ai := ""                      ; rebuilt lazily with the new endpoint/limits
        if new["pauseHotkey"] != this.cfg["pauseHotkey"] {
            old := this.cfg["pauseHotkey"]
            try Hotkey(new["pauseHotkey"], (*) => this.TogglePause(), "On")
            catch {
                this.Log(Map("event", "error", "message", "bad pauseHotkey '" new["pauseHotkey"] "', kept '" old "'"))
                new["pauseHotkey"] := old
            }
            if new["pauseHotkey"] != old {
                try Hotkey(old, "Off")
                this.cfg["pauseHotkey"] := new["pauseHotkey"]
            }
            this.pauseChord := Engine.ParseChord(this.cfg["pauseHotkey"])
        }
        this.StopFocusWatch()
        this.StartFocusWatch()
        this.RegisterActionHotkeys()
        this.focusHwnd := 0            ; re-detect the current field under the new mode
        this.Reset()
        this.Log(Map("event", "settings-reloaded", "theme", this.cfg["theme"] = "auto" ? "system" : this.cfg["theme"]))
    }

    Reload() {
        this.ReloadSettings()
        this.Log(Map("event", "reloaded", "notes", this.store.count))
    }

    FileOp(op, c) {
        path := c.Has("path") ? String(c["path"]) : ""
        try {
            if path = ""
                throw Error("path is required")
            if op = "export" {
                r := Map("count", this.store.Export(path))
            } else {
                r := this.store.Import(path)
            }
        } catch as e {
            this.Log(Map("event", "file-ack", "op", op, "ok", 0, "path", path, "error", e.Message))
            return
        }
        ev := Map("event", "file-ack", "op", op, "ok", 1, "path", path)
        for k, v in r
            ev[k] := v
        this.Log(ev)
        if op = "import"
            this.Log(Map("event", "notes", "items", this.NoteItems()))
    }

    NoteItems() {
        out := []
        for n in this.store.All()
            out.Push(Map("id", n["id"], "title", n["title"], "body", n["text"], "tags", n["tags"], "apps", n["apps"],
                "uses", n["uses"], "last_used", n["last"]))
        return out
    }

    NoteOp(op, c) {
        id := c.Has("id") ? String(c["id"]) : ""
        try {
            switch op {
                case "add": id := this.store.Add(c)
                case "update": this.store.Update(id, c)
                case "delete": this.store.Delete(id)
            }
        } catch as e {
            this.Log(Map("event", "note-ack", "op", op, "ok", 0, "id", id, "error", e.Message))
            return
        }
        this.Log(Map("event", "note-ack", "op", op, "ok", 1, "id", id))
        this.Log(Map("event", "notes", "items", this.NoteItems()))
        this.Hide()
    }

    ; JSON command from a UI (headless) or CLI
    Command(text) {
        try c := Json.Parse(text)
        catch
            return
        if !(c is Map) || !c.Has("cmd")
            return
        switch c["cmd"] {
            case "pick": this.Accept(c.Has("id") ? c["id"] : "")
            case "nav": this.SelectIndex(c.Has("index") ? Integer(c["index"]) : 0)
            case "close": this.Dismiss()
            case "pause": this.SetPaused(true)
            case "resume": this.SetPaused(false)
            case "reload", "reload-settings": this.Reload()
            case "export-notes": this.FileOp("export", c)
            case "import-notes": this.FileOp("import", c)
            case "list-notes": this.Log(Map("event", "notes", "items", this.NoteItems()))
            case "add-note": this.NoteOp("add", c)
            case "update-note": this.NoteOp("update", c)
            case "delete-note": this.NoteOp("delete", c)
            case "ready":
                this.Log(Map("event", "theme", "mode", this.cfg["theme"] = "auto" ? "system" : this.cfg["theme"]))
            case "ai-context":
                if c.Has("text") {
                    t := String(c["text"])
                    n := this.cfg["aiContextChars"]
                    this.aiCtx := n > 0 && StrLen(t) > n ? SubStr(t, -n) : t
                    this.Log(Map("event", "ai-context", "chars", StrLen(this.aiCtx)))   ; length only, never the text
                }
            case "action": this.RunAction(c.Has("name") ? String(c["name"]) : "", c.Has("instruction") ? String(c["instruction"]) : "")
            case "undo": this.UndoLast()
            case "set-key": this.SetKey(c.Has("key") ? String(c["key"]) : "")
            case "clear-key": this.ClearKey()
            case "key-status":
                st := Secret.Status(this.DataFolder())
                this.Log(Map("event", "key-status", "present", st["present"], "bytes", st["bytes"], "store", st["store"]))
            case "model-status": this.ModelStatus()
            case "actions": this.Log(Map("event", "actions", "items", Actions.List()))
            case "quit": ExitApp()
        }
    }
}
