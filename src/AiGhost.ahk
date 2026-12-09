#Requires AutoHotkey v2.0
; AI ghost: async completion client for a local llama.cpp server (llama-server /completion).
; The model runs on the user's own machine; text never leaves the PC and is never logged.
; BuildPrompt/CleanCompletion/JoinTyped are pure and unit-tested; the HTTP layer is async
; (WinHTTP events) so typing is never blocked, and a new request cancels the old one.

class AiGhost {
    __New(cfg, onDone) {
        this.endpoint := RTrim(String(cfg["aiEndpoint"]), "/")
        this.maxWords := Integer(cfg["aiMaxWords"])
        this.timeoutMs := Integer(cfg["aiTimeoutMs"])
        this.onDone := onDone          ; onDone(id, text, ms, tps); text "" = failed
        this.reqId := 0
        this.pending := false
        this.sentAt := 0
        this.whr := ""
        this.lastError := ""
        this.timeoutFn := ObjBindMethod(this, "OnTimeout")
    }

    ; words are the user-facing unit; give the server headroom (~2 tokens/word)
    MaxTokens() => this.maxWords * 2 + 8

    static BuildPrompt(context, typed, maxWords) {
        p := "Continue the user's text with at most " maxWords " words. Reply with only the continuation: no quotes, no explanation, no repetition of the user's text."
        if context != ""
            p .= "`nContext: " context
        p .= "`nUser text: " typed "`nContinuation:"
        return p
    }

    ; Display/paste joining: a space unless the typed text ends in space or the
    ; continuation starts with space or punctuation.
    static JoinTyped(typed, cont) {
        if typed = "" || cont = ""
            return cont
        last := SubStr(typed, -1)
        first := SubStr(cont, 1, 1)
        if last = " " || last = "`n" || first = " " || InStr(".,;:!?)]}'`"-", first)
            return cont
        return " " cont
    }

    ; One line, unquoted, capped at maxWords words; "" when nothing usable came back.
    static CleanCompletion(raw, maxWords) {
        s := Trim(StrReplace(StrReplace(String(raw), "`r", ""), "`n", " "), " `t")
        s := Trim(s, '"')
        if s = ""
            return ""
        words := StrSplit(s, " ")
        if words.Length > maxWords {
            s := ""
            loop maxWords
                s .= (A_Index = 1 ? "" : " ") words[A_Index]
        }
        return s
    }

    ; Fire a completion request; any previous request is cancelled. Never throws.
    Request(prompt) {
        this.Cancel()
        this.reqId++
        id := this.reqId
        try {
            body := Json.Stringify(Map(
                "prompt", prompt,
                "n_predict", this.MaxTokens(),
                "temperature", 0.2,
                "cache_prompt", true,
                "stream", false,
                "stop", ["`n"]))
            whr := ComObject("WinHttp.WinHttpRequest.5.1")
            whr.Open("POST", this.endpoint "/completion", true)
            whr.SetRequestHeader("Content-Type", "application/json")
            this.whr := whr
            ComObjConnect(whr, AiGhost.Sink(this, id))
            this.pending := true
            this.sentAt := A_TickCount
            whr.Send(body)
            SetTimer(this.timeoutFn, -this.timeoutMs)
        } catch as e {
            this.pending := false
            this.lastError := e.Message " (" e.What " line " e.Line ")"
            this.onDone.Call(id, "", 0, 0)
        }
    }

    Cancel() {
        SetTimer(this.timeoutFn, 0)
        if this.pending {
            try this.whr.Abort()
            this.pending := false
        }
        this.reqId++                 ; any in-flight response is now stale
    }

    OnTimeout() {
        if !this.pending
            return
        id := this.reqId
        try this.whr.Abort()
        this.pending := false
        this.onDone.Call(id, "", this.timeoutMs, 0)
    }

    Finish(id) {
        if id != this.reqId || !this.pending
            return
        this.pending := false
        SetTimer(this.timeoutFn, 0)
        ms := A_TickCount - this.sentAt
        text := "", tps := 0
        try {
            status := this.whr.Status
            if status != 200 {
                this.lastError := "http " status
                this.onDone.Call(id, "", ms, 0)
                return
            }
            doc := Json.Parse(this.whr.ResponseText)
            if doc.Has("content")
                text := doc["content"]
            if doc.Has("timings") && doc["timings"].Has("predicted_per_second")
                tps := doc["timings"]["predicted_per_second"]
        } catch as e {
            this.lastError := "finish: " e.Message
            text := ""
        }
        this.onDone.Call(id, text, ms, tps)
    }

    Fail(id) {
        if id != this.reqId
            return
        this.pending := false
        SetTimer(this.timeoutFn, 0)
        this.lastError := "winhttp onerror"
        this.onDone.Call(id, "", A_TickCount - this.sentAt, 0)
    }

    ; WinHTTP async event sink
    class Sink {
        __New(owner, id) {
            this.owner := owner
            this.id := id
        }
        OnResponseFinished(*) => this.owner.Finish(this.id)
        OnError(*) => this.owner.Fail(this.id)
    }
}
