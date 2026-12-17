#Requires AutoHotkey v2.0
; In-place actions: the model changes what is already on screen instead of offering a card.
;   rewrite / shorten  replace the selection with an edit of it
;   expand             continue the selection, or the text at the caret
;   fill               write the content of the field the user is in
;
; Everything here is pure and unit-tested: the specs, the messages sent to the model, the
; cleaning of the reply, the word caps, and the decision about what gets pasted where.
; The engine owns the parts that touch the desktop (reading the selection, pasting, undo).

class Actions {
    static Names() => ["rewrite", "expand", "shorten", "fill"]

    static Specs() {
        return Map(
            "rewrite", Map("name", "rewrite", "label", "Rewrite", "mode", "replace", "needs", "selection",
                "multiline", 1, "ratio", 1.25, "floor", 12,
                "system", "You edit text in place for a desktop user. Reply with the replacement text only: "
                    . "no preamble, no labels, no quotes, no markdown fences. Keep the same language, the same "
                    . "facts and the same meaning; fix grammar and awkward phrasing; keep the author's voice.",
                "user", "Rewrite this text:"),
            "expand", Map("name", "expand", "label", "Expand", "mode", "append", "needs", "any",
                "multiline", 1, "ratio", 0, "floor", 60,
                "system", "You continue the user's text in place. Reply with only the words that should be typed "
                    . "next: no preamble, no labels, no quotes. Keep the same language and voice, write 1 to 3 "
                    . "sentences, and never repeat the text so far.",
                "user", "Text so far:"),
            "shorten", Map("name", "shorten", "label", "Shorten", "mode", "replace", "needs", "selection",
                "multiline", 1, "ratio", 0.6, "floor", 8,
                "system", "You shorten the user's text in place. Reply with the shortened text only: no preamble, "
                    . "no labels, no quotes. Keep every fact, number and name; cut words, not meaning.",
                "user", "Shorten this text:"),
            "fill", Map("name", "fill", "label", "Fill", "mode", "replace", "needs", "any",
                "multiline", 0, "ratio", 0, "floor", 40,
                "system", "You write the content of one form field in a desktop app. Reply with the field's "
                    . "content only: no labels, no quotes, no explanation, one line.",
                "user", "Field:")
        )
    }

    static Spec(name) {
        s := Actions.Specs()
        if !s.Has(name)
            throw Error("unknown action: " name)
        return s[name]
    }

    ; Descriptor list for a UI that wants to draw the actions without hard-coding them.
    static List() {
        out := []
        for n in Actions.Names() {
            s := Actions.Spec(n)
            out.Push(Map("name", n, "label", s["label"], "mode", s["mode"], "needs", s["needs"]))
        }
        return out
    }

    ; The words the model is asked for, as chat messages (any dialect renders from these).
    ; ctx: Map with optional exe, title, instruction.
    static Messages(spec, text, ctx := "") {
        ctxText := ""
        if IsObject(ctx) {
            title := ctx.Has("title") ? Trim(String(ctx["title"])) : ""
            exe := ctx.Has("exe") ? Trim(String(ctx["exe"])) : ""
            if title != "" || exe != ""
                ctxText := title (exe != "" ? (title != "" ? " (" exe ")" : exe) : "")
            if ctx.Has("instruction") && Trim(String(ctx["instruction"])) != ""
                ctxText := Trim(String(ctx["instruction"])) (ctxText != "" ? " [" ctxText "]" : "")
        }
        user := ""
        if spec["name"] = "fill" {
            user := spec["user"] " " (ctxText = "" ? "an empty field of the focused window" : ctxText)
            if text != ""
                user .= "`n`nIt currently holds:`n" text
        } else {
            user := spec["user"]
            if text != ""
                user .= "`n`n" text
            if ctxText != ""
                user .= "`n`nField: " ctxText
        }
        return [Map("role", "system", "content", spec["system"]), Map("role", "user", "content", user)]
    }

    ; Word budget for the reply, from the input length. Generous tokens: ~2 per word.
    static WordCap(spec, text) {
        base := Actions.WordCount(text)
        cap := spec["ratio"] > 0 ? Ceil(base * spec["ratio"]) : 0
        return Max(spec["floor"], cap)
    }

    static MaxTokens(spec, text) => Actions.WordCap(spec, text) * 2 + 16

    static WordCount(s) {
        t := Trim(RegExReplace(String(s), "\s+", " "))
        if t = ""
            return 0
        n := 0
        for w in StrSplit(t, " ")
            if w != ""
                n++
        return n
    }

    static CapWords(s, maxWords) {
        words := StrSplit(Trim(s), " ")
        if words.Length <= maxWords
            return Trim(s)
        out := ""
        loop maxWords
            out .= (A_Index = 1 ? "" : " ") words[A_Index]
        return out
    }

    ; One usable piece of text from whatever the model said: no fences, no preamble,
    ; no echoed label, no wrapping quotes, no runs of blank lines.
    static Clean(raw, spec) {
        s := StrReplace(StrReplace(String(raw), "`r`n", "`n"), "`r", "`n")
        if RegExMatch(s, "s)^\s*[\x60]{3}[a-zA-Z0-9+-]*\n(.*?)\n?[\x60]{3}\s*$", &m)
            s := m[1]
        s := Trim(s, " `t`n")
        if InStr(StrLower(SubStr(s, 1, 40)), "here") && RegExMatch(s, "s)^[^\n]{0,80}:\s*\n+(.+)$", &m)
            s := m[1]
        s := Trim(s, " `t`n")
        if (SubStr(s, 1, 1) = '"' && SubStr(s, -1) = '"') || (SubStr(s, 1, 1) = Chr(0x201C) && SubStr(s, -1) = Chr(0x201D))
            s := Trim(SubStr(s, 2, StrLen(s) - 2), " `t`n")
        if RegExMatch(s, "i)^(rewritten|shortened|expanded|filled|result|output)\s*(text|content)?\s*:\s*", &m)
            s := Trim(SubStr(s, StrLen(m[0]) + 1), " `t`n")
        s := RegExReplace(s, "\n{3,}", "`n`n")
        if spec["multiline"] = 0
            s := Trim(RegExReplace(s, "\s*\n+\s*", " "), " `t")
        return Trim(s, " `t`n")
    }

    ; What actually gets pasted, and whether anything is erased first.
    ;   replace, selection      -> the reply, over the selection (the selection is replaced by paste)
    ;   append,  selection      -> original + continuation, over the selection
    ;   append,  no selection   -> the continuation at the caret
    static Apply(spec, src, original, reply) {
        if spec["mode"] = "append" && src = "selection"
            return Map("text", original AiGhost.JoinTyped(original, reply), "erase", 0)
        return Map("text", reply, "erase", 0)
    }
}
