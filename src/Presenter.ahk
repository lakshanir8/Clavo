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
    }

    static Flat(s, n) {
        s := StrReplace(StrReplace(s, "`r", ""), "`n", " ⏎ ")
        return StrLen(s) > n ? SubStr(s, 1, n - 1) "…" : s
    }

    Render(items, selected, x, y) {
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
        MonitorGetWorkArea(MonitorGetPrimary(), &l, &t, &rt, &b)
        px := Min(Max(x, l), rt - this.w - 8)
        py := y + 6
        if py + h > b
            py := Max(t, y - h - 30)
        this.g.Show("NoActivate x" px " y" py " w" this.w " h" h)
        this.shown := true
        this.rect := Map("x", px, "y", py, "w", this.w, "h", h)
    }

    Hide() {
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
    }
    ; query is attached by the engine through this.query before Render
    Render(items, selected, x, y) {
        out := []
        for it in items
            out.Push(Map("id", it["id"], "title", it["title"], "body", it["text"],
                "tags", it["tags"], "apps", it["apps"], "score", it["score"]))
        this.emit.Call(Map("event", "results", "query", this.query, "selected", selected, "x", x, "y", y, "items", out))
    }
    Hide() => this.emit.Call(Map("event", "hide"))
}
