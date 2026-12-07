#Requires AutoHotkey v2.0
; Match-anywhere, case-insensitive, multi-word (every word must hit title, text or a tag).

class Matcher {
    static Tokens(query) {
        out := []
        for t in StrSplit(Trim(query), [" ", "`t"])
            if t != ""
                out.Push(StrReplace(t, "\E", ""))
        return out
    }

    ; Returns 0 for no match, else a positive relevance score.
    static Score(note, tokens) {
        if tokens.Length = 0
            return 0
        title := note["title"], text := note["text"]
        tagStr := ""
        for t in note["tags"]
            tagStr .= t "`n"
        total := 0
        for tok in tokens {
            pt := InStr(title, tok), px := InStr(text, tok), pg := InStr(tagStr, tok)
            if !pt && !px && !pg
                return 0
            s := 10
            for t in note["tags"] {
                if t = tok
                    s += 25
                else if InStr(t, tok) = 1
                    s += 15
            }
            if pt && Matcher.WordStart(title, tok)
                s += 14
            if px && Matcher.WordStart(text, tok)
                s += 8
            if pt = 1 || px = 1
                s += 10
            pos := pt ? pt : (px ? px : 1)
            s -= Min(pos, 60) / 12
            total += s
        }
        return total
    }

    static WordStart(hay, tok) => RegExMatch(hay, "i)(?<![\p{L}\p{N}])\Q" tok "\E")
}
