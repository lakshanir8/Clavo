#Requires AutoHotkey v2.0
; Presenter interface. The engine only talks to a presenter, so a richer UI can replace the native one.
;   Render(items, selected, x, y)   show or update the list (selected is 1-based)
;   Hide()
; NativePresenter: small always-on-top, non-activating card (AutoHotkey GUI).
; HeadlessPresenter: draws nothing; emits JSON events (see docs/INTERFACE.md).

class NativePresenter {
    __New(settings) {
        theme := settings["theme"]
        light := theme = "light" || (theme = "auto" && Win.SystemIsLight())
        this.bg := light ? "FFFFFF" : "202225"
        this.fg := light ? "1F2328" : "E6E8EB"
        this.sub := light ? "6B7280" : "9AA0A6"
        this.sel := light ? "DDEBFF" : "2F4F7F"
        this.max := settings["maxResults"]
        this.w := 520
        this.g := Gui("+AlwaysOnTop -Caption +ToolWindow +Border +E0x08000000", "Clavo")
        this.g.BackColor := this.bg
        this.g.MarginX := 0, this.g.MarginY := 0
        this.rows := []
        loop this.max {
            y := (A_Index - 1) * 44
            t := this.g.AddText("x0 y" y " w" this.w " h22 +0x200 c" this.fg " Background" this.bg, "")
            s := this.g.AddText("x0 y" (y + 22) " w" this.w " h20 +0x200 c" this.sub " Background" this.bg, "")
            t.SetFont("s10 w600", "Segoe UI")
            s.SetFont("s8", "Segoe UI")
            this.rows.Push([t, s])
        }
        this.shown := false
        this.rect := ""
        ; inline ghost: click-through grey text overlaid at the caret (ghost focus mode)
        this.ghost := ""
        this.gg := Gui("+AlwaysOnTop -Caption +ToolWindow +E0x08000000 +E0x20", "ClavoGhost")
        this.gg.BackColor := "EA00EA"
        this.gg.MarginX := 0, this.gg.MarginY := 0
        this.gtext := this.gg.AddText("c808080 BackgroundTrans", "")
        this.gtext.SetFont("s11 italic", "Segoe UI")
        WinSetTransColor("EA00EA", this.gg.Hwnd)
        this.gshown := false
    }

    static Flat(s, n) {
        s := StrReplace(StrReplace(s, "`r", ""), "`n", " ⏎ ")
        return StrLen(s) > n ? SubStr(s, 1, n - 1) "…" : s
    }

    ; Each stage of a render is announced before it runs, but only when a logger is attached
    ; (CLAVO_TRACE_PRESENTER=1, see PromptPocket.ahk). A presenter call that never returns takes the
    ; whole single-threaded engine with it - no timers, no journal - so the last stage announced is
    ; the only thing that can say where it stopped.
    Step(name) {
        if this.HasOwnProp("logger") && this.logger
            try this.logger.Call(name)
    }

    Render(items, selected, x, y) {
        this.Step("render")
        if this.ghost != "" {
            if this.shown {
                this.g.Hide()
                this.shown := false
            }
            this.gtext.Text := this.ghost
            w := 12 + StrLen(this.ghost) * 8   ; text controls do not auto-grow on .Text; estimate
            this.gtext.Move(0, 0, w, 22)
            this.gg.Show("NoActivate x" x " y" Max(0, y - 24) " w" w " h22")
            this.gshown := true
            this.rect := Map("x", x, "y", Max(0, y - 24), "w", w, "h", 22)
            return
        }
        if this.gshown {
            this.gg.Hide()
            this.gshown := false
        }
        this.Step("rows")
        for i, r in this.rows {
            if i > items.Length {
                r[1].Visible := false, r[2].Visible := false
                continue
            }
            it := items[i]
            bg := i = selected ? this.sel : this.bg
            head := it["title"] != "" ? it["title"] : NativePresenter.Flat(it["text"], 60)
            tags := ""
            for t in it["tags"]
                tags .= "#" t " "
            sub := (it["title"] != "" ? NativePresenter.Flat(it["text"], 50) "   " : "") tags
            r[1].Opt("Background" bg), r[2].Opt("Background" bg)
            r[1].Text := " " head
            r[2].Text := " " sub
            r[1].Visible := true, r[2].Visible := true
            r[1].Redraw(), r[2].Redraw()
        }
        h := items.Length * 44
        this.Step("monitor")
        MonitorGetWorkArea(MonitorGetPrimary(), &l, &t, &rt, &b)
        px := Min(Max(x, l), rt - this.w - 8)
        py := y + 6
        if py + h > b
            py := Max(t, y - h - 30)
        this.Step("show")
        this.g.Show("NoActivate x" px " y" py " w" this.w " h" h)
        this.Step("shown")
        this.shown := true
        this.rect := Map("x", px, "y", py, "w", this.w, "h", h)
    }

    Hide() {
        if this.gshown {
            this.gg.Hide()
            this.gshown := false
        }
        if this.shown {
            this.g.Hide()
            this.shown := false
        }
    }
}

class HeadlessPresenter {
    __New(emit) {
        this.emit := emit
        this.query := ""
        this.ghost := ""
    }
    ; query and ghost are attached by the engine before Render
    Render(items, selected, x, y) {
        out := []
        for it in items
            out.Push(Map("id", it["id"], "title", it["title"], "body", it["text"],
                "tags", it["tags"], "apps", it["apps"], "score", it["score"]))
        ev := Map("event", "results", "query", this.query, "selected", selected, "x", x, "y", y, "items", out)
        if this.ghost != ""
            ev["ghost"] := this.ghost
        this.emit.Call(ev)
    }
    Hide() => this.emit.Call(Map("event", "hide"))
}
