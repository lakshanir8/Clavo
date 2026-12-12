#Requires AutoHotkey v2.0
; AI ghost: completion client for a local llama.cpp server (llama-server /completion).
; The model runs on the user's own machine; text never leaves the PC and is never logged.
; BuildPrompt/CleanCompletion/JoinTyped are pure and unit-tested. The HTTP layer is
; async WITHOUT COM event sinks (WinHttpRequest connection points fail with
; E_NOINTERFACE on some systems): Send() returns at once and a 60 ms timer polls
; WaitForResponse(0), so typing is never blocked and a new request cancels the old one.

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
        this.prompt := ""              ; kept so a rejected request can be re-sent plainly
        this.plainSent := false
        this.pollFn := ObjBindMethod(this, "Poll")
    }

    ; words are the user-facing unit; give the server headroom (~2 tokens/word)
    MaxTokens() => this.maxWords * 2 + 8

    ; Qwen2.5-Instruct is a chat model: a plain-text prompt makes it echo the input or the
    ; instruction, and it rambles past maxWords. Wrap it in the model's ChatML template and
    ; show two worked examples so the reply is new words only (bench/ab-prompts.json, 24 prompts,
    ; 0.5B: echo 13/24 -> 0/24, prompt leakage 2/24 -> 0/24, median 2.7 s -> 1.0 s).
    static BuildPrompt(context, typed, maxWords) {
        sys := "You continue text the user is still typing. Write NEW words that follow on from the last word they typed. "
            . "Never repeat the text so far or the context: the reader has already read those words. At most " maxWords " words, one line, no labels, no quotes, no explanation."
        p := "<|im_start|>system`n" sys "<|im_end|>`n"
        p .= "<|im_start|>user`nContext: The courier collects the samples on Monday.`nText so far: I have packed everything and<|im_end|>`n"
            . "<|im_start|>assistant`nwill send you the tracking number once it is picked up.<|im_end|>`n"
        p .= "<|im_start|>user`nText so far: Grocery list: coffee, milk,<|im_end|>`n"
            . "<|im_start|>assistant`neggs, bread and the oat flour Ravi likes.<|im_end|>`n"
        p .= "<|im_start|>user`n"
        if context != ""
            p .= "Context: " context "`n"
        p .= "Text so far: " typed "<|im_end|>`n<|im_start|>assistant`n"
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
        this.prompt := prompt
        this.plainSent := false
        this.Send(this.Body(prompt, false))
    }

    ; The body is built by hand: AHK has no boolean type (true/false are 1/0), so
    ; Json.Stringify would emit "stream":0, which llama.cpp rejects (400).
    ; plain=true is the fallback for a llama-server that does not know the sampler fields.
    Body(prompt, plain) {
        b := '{"prompt":' Json.Quote(prompt)
            . ',"n_predict":' this.MaxTokens()
            . ',"temperature":0.2,"cache_prompt":true,"stream":false'
        if plain
            return b . ',"stop":["\n"]}'
        b .= ',"stop":["\n","\n\n","<|im_end|>","<|im_start|>"]'
            . ',"repeat_penalty":1.15,"repeat_last_n":512'
            . ',"dry_multiplier":1.5,"dry_base":1.75,"dry_allowed_length":1,"dry_penalty_last_n":1024}'
        return b
    }

    Send(body) {
        try {
            whr := ComObject("WinHttp.WinHttpRequest.5.1")
            whr.Open("POST", this.endpoint "/completion", true)
            whr.SetRequestHeader("Content-Type", "application/json")
            whr.Send(body)
            this.whr := whr
            this.pending := true
            this.sentAt := A_TickCount
            SetTimer(this.pollFn, 60)
            return true
        } catch as e {
            this.pending := false
            this.lastError := e.Message " (" e.What " line " e.Line ")"
            this.onDone.Call(this.reqId, "", 0, 0)
            return false
        }
    }

    Cancel() {
        SetTimer(this.pollFn, 0)
        if this.pending {
            try this.whr.Abort()
            this.pending := false
        }
        this.reqId++                 ; any in-flight response is now stale
    }

    ; 60 ms heartbeat: response ready? timed out?
    Poll() {
        if !this.pending
            return SetTimer(this.pollFn, 0)
        if A_TickCount - this.sentAt > this.timeoutMs {
            try this.whr.Abort()
            this.pending := false
            SetTimer(this.pollFn, 0)
            this.lastError := "timeout"
            return this.onDone.Call(this.reqId, "", this.timeoutMs, 0)
        }
        done := false
        try done := this.whr.WaitForResponse(0)
        catch as e {
            this.pending := false
            SetTimer(this.pollFn, 0)
            this.lastError := "poll: " e.Message
            return this.onDone.Call(this.reqId, "", A_TickCount - this.sentAt, 0)
        }
        if !done
            return
        this.pending := false
        SetTimer(this.pollFn, 0)
        ms := A_TickCount - this.sentAt
        text := "", tps := 0
        try {
            status := this.whr.Status
            if status = 400 && !this.plainSent {
                ; A llama-server too old for the sampler fields answers 400. Send the plain
                ; body once, so an old server degrades to a plain completion instead of nothing.
                this.plainSent := true
                return this.Send(this.Body(this.prompt, true))
            }
            if status != 200 {
                detail := ""
                try detail := SubStr(StrReplace(StrReplace(this.whr.ResponseText, "`n", " "), "`r", ""), 1, 180)
                this.lastError := "http " status (detail != "" ? " - " detail : "")
                return this.onDone.Call(this.reqId, "", ms, 0)
            }
            doc := Json.Parse(this.whr.ResponseText)
            if doc.Has("content")
                text := doc["content"]
            if doc.Has("timings") && doc["timings"].Has("predicted_per_second")
                tps := doc["timings"]["predicted_per_second"]
        } catch as e {
            this.lastError := "read: " e.Message
            text := ""
        }
        this.onDone.Call(this.reqId, text, ms, tps)
    }
}
