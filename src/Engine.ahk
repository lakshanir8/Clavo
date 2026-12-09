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
        this.ai := ""                  ; AiGhost client, created lazily (ghostSource "ai")
        this.aiGhostText := ""         ; current AI ghost ("" = none)
        this.aiCtx := ""               ; field/page context for the model (memory only, never logged)
        this.aiReqQ := ""              ; typed buffer the in-flight request was made for
        this.aiDebounce := ObjBindMethod(this, "AiFire")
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
        if this.cfg["logFile"] != ""
            try FileAppend(Json.Stringify(ev, "", "") "`n", this.cfg["logFile"], "UTF-8")
        if this.cfg["headless"]
            Engine.Stdout(Json.Stringify(ev, "", ""))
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
        this.chars := []
        this.dismissed := false
        if this.ai
            this.ai.Cancel()
        this.Hide()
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
        det := Focus.Detect()
        id := det ? det["hwnd"] : 0
        if id = this.focusHwnd
            return
        this.focusHwnd := id
        this.Reset()                 ; leaving a field clears the buffer and any popup
        if !det
            return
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
                this.ai := AiGhost(this.cfg, ObjBindMethod(this, "AiDone"))
            this.aiReqQ := q
            this.ai.Request(AiGhost.BuildPrompt(this.aiCtx, q, this.cfg["aiMaxWords"]))
            this.Log(Map("event", "ai-request", "chars", StrLen(q), "ctxChars", StrLen(this.aiCtx)))
        } catch as e {
            this.Log(Map("event", "ai-error", "message", "fire: " e.Message))
        }
    }

    ; Completion arrived (text "" = failed/slow: stay silent, notes ghost is unaffected).
    AiDone(id, text, ms, tps) {
        if !this.ai || id != this.ai.reqId || this.paused || this.dismissed
            return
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
        pos := Win.CaretPos()
        this.visible := true
        if this.ui.HasOwnProp("query")
            this.ui.query := q
        this.SyncGhost()
        this.lastPos := pos
        this.ui.Render(this.items, this.sel, pos["x"], pos["y"])
        SetTimer(this.repos, -50)
        ev := Map("event", "show", "query", q, "selected", this.sel, "top", this.items[1]["id"], "count", this.items.Length,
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
    Reposition() {
        if !this.visible || this.items.Length = 0
            return
        pos := Win.CaretPos()
        if this.lastPos.Has("x") && pos["x"] = this.lastPos["x"] && pos["y"] = this.lastPos["y"]
            return
        this.lastPos := pos
        this.ui.Render(this.items, this.sel, pos["x"], pos["y"])
        ev := Map("event", "caret", "caretX", pos["x"], "caretY", pos["y"], "caretSrc", pos["src"])
        if this.ui.HasOwnProp("rect") && IsObject(this.ui.rect) {
            r := this.ui.rect
            ev["popX"] := r["x"], ev["popY"] := r["y"]
        }
        this.Log(ev)
    }

    Hide() {
        this.aiGhostText := ""
        if this.ui.HasOwnProp("ghost")
            this.ui.ghost := ""
        if !this.visible
            return
        this.visible := false
        this.items := []
        this.sel := 1
        this.ui.Hide()
        this.Log(Map("event", "hide"))
    }

    Move(d) {
        if !this.visible || this.items.Length = 0
            return
        n := this.items.Length
        this.sel := Mod(this.sel - 1 + d + n, n) + 1
        pos := Win.CaretPos()
        this.SyncGhost()
        this.ui.Render(this.items, this.sel, pos["x"], pos["y"])
        this.Log(Map("event", "select", "selected", this.sel, "id", this.items[this.sel]["id"]))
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
        this.Reset()
        this.Log(Map("event", this.paused ? "paused" : "resumed"))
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
            "ghostSource", "aiEndpoint", "aiMaxWords", "aiDebounceMs", "aiTimeoutMs", "aiContextChars"]
            this.cfg[k] := new[k]
        this.ai := ""                      ; rebuilt lazily with the new endpoint/limits
        if new["pauseHotkey"] != this.cfg["pauseHotkey"] {
            old := this.cfg["pauseHotkey"]
            try Hotkey(new["pauseHotkey"], (*) => this.SetPaused(!this.paused), "On")
            catch {
                this.Log(Map("event", "error", "message", "bad pauseHotkey '" new["pauseHotkey"] "', kept '" old "'"))
                new["pauseHotkey"] := old
            }
            if new["pauseHotkey"] != old {
                try Hotkey(old, "Off")
                this.cfg["pauseHotkey"] := new["pauseHotkey"]
            }
        }
        this.StopFocusWatch()
        this.StartFocusWatch()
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
            case "quit": ExitApp()
        }
    }
}
