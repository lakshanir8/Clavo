#Requires AutoHotkey v2.0
; Combines match score, per-app rules, usage frequency and recency.

class Ranker {
    ; ctx: Map("exe", "chrome.exe", "title", "window title")
    static AppMatches(note, ctx) {
        for a in note["apps"] {
            if InStr(ctx["exe"], a) || InStr(ctx["title"], a)
                return true
        }
        return false
    }

    static Rank(store, query, ctx, limit := 5) {
        tokens := Matcher.Tokens(query)
        scored := []
        for idx, n in store.Candidates(tokens) {
            appRule := n["apps"].Length > 0
            appHit := appRule && Ranker.AppMatches(n, ctx)
            if appRule && !appHit
                continue                       ; tagged for other apps only
            if tokens.Length {
                base := Matcher.Score(n, tokens)
                if !base
                    continue
            } else
                base := 1                      ; empty query: browse by usage and app
            s := base + Ranker.UsageBoost(n) + (appHit ? 30 : 0) - idx * 0.001
            scored.Push(Map("note", n, "score", s))
        }
        ; partial selection of the top `limit` (candidate lists can reach a few hundred)
        out := []
        loop Min(limit, scored.Length) {
            best := 1
            for i, r in scored
                if r["score"] > scored[best]["score"]
                    best := i
            n := scored[best]["note"]
            out.Push(Map("id", n["id"], "title", n["title"], "text", n["text"],
                "tags", n["tags"], "apps", n["apps"], "score", Round(scored[best]["score"], 2)))
            scored.RemoveAt(best)
        }
        return out
    }
    static UsageBoost(n) {
        if n["uses"] < 1 || n["last"] = ""
            return 0
        age := Max(0, DateDiff(A_Now, n["last"], "Seconds")) / 86400
        return Min(Ln(n["uses"] + 1) * 6, 24) + 10 * Exp(-age / 14)
    }
}
