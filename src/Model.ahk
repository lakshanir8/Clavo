#Requires AutoHotkey v2.0
; The model layer: two routes and no third.
;
;   local  a model on this machine, reached over loopback only. No account, no key, no
;          network, no bill. Default: llama.cpp `llama-server` (/completion, ChatML).
;          `localApi: "openai"` points it at Ollama, LM Studio or any OpenAI-compatible
;          local server instead (/v1/chat/completions). A non-loopback address is refused.
;   key    the user's own API key to a provider they already use (/v1/chat/completions, or
;          Anthropic's /v1/messages). The key is DPAPI-protected at rest (src/Secret.ahk)
;          and goes only to the endpoint the user configured.
;
; Clavo itself has no account, no proxy, no server and no billing. Nothing in this file
; contacts anything other than the route above.
;
; Transport is async without COM event sinks (connection points fail with E_NOINTERFACE on
; some machines): Send() returns at once and a timer polls WaitForResponse(0), so typing is
; never blocked and a new request cancels the old one.

class Model {
    static IsLoopback(url) {
        m := ""
        if !RegExMatch(url, "i)^https?://(\[[^\]]+\]|[^/:?#]+)", &m)
            return false
        h := StrLower(m[1])
        return h = "127.0.0.1" || h = "localhost" || h = "[::1]" || h = "::1"
    }

    ; What the settings point at. Never throws: anything wrong lands in "why" with ok=0.
    static Route(cfg, key := "") {
        if cfg["modelRoute"] = "key" {
            base := RTrim(Trim(String(cfg["keyBase"])), "/")
            api := cfg["keyApi"] = "anthropic" ? "anthropic" : "openai"
            modelName := Trim(String(cfg["keyModel"]))
            if base = ""
                return Map("route", "key", "ok", 0, "why", "keyBase is empty")
            if !RegExMatch(base, "i)^https?://[^/]")
                return Map("route", "key", "ok", 0, "why", "keyBase is not an http(s) URL")
            if modelName = ""
                return Map("route", "key", "ok", 0, "why", "keyModel is not set")
            if Trim(String(key)) = ""
                return Map("route", "key", "ok", 0, "why", "no API key stored")
            return Map("route", "key", "ok", 1, "api", api, "base", base, "model", modelName, "key", String(key))
        }
        base := RTrim(Trim(String(cfg["aiEndpoint"])), "/")
        api := cfg["localApi"] = "openai" ? "openai" : "llamacpp"
        if base = ""
            return Map("route", "local", "ok", 0, "why", "aiEndpoint is empty")
        if !Model.IsLoopback(base)
            return Map("route", "local", "ok", 0, "why", "the local route must be loopback, got " base)
        return Map("route", "local", "ok", 1, "api", api, "base", base, "model", Trim(String(cfg["localModel"])), "key", "")
    }

    static Url(route) {
        base := route["base"]
        v1 := RegExMatch(base, "i)/v1$")
        if route["api"] = "llamacpp"
            return base "/completion"
        if route["api"] = "openai"
            return base (v1 ? "/chat/completions" : "/v1/chat/completions")
        return base (v1 ? "/messages" : "/v1/messages")
    }

    ; ChatML: the template llama.cpp /completion wants, and the one the measured bench used.
    static ChatML(messages) {
        s := ""
        for m in messages
            s .= "<|im_start|>" m["role"] "`n" m["content"] "<|im_end|>`n"
        return s "<|im_start|>assistant`n"
    }

    static GhostMessages(ctx, typed, maxWords) => AiGhost.Messages(ctx, typed, maxWords)

    static MessagesJson(messages) {
        s := "["
        for i, m in messages
            s .= (i > 1 ? "," : "") '{"role":' Json.Quote(m["role"]) ',"content":' Json.Quote(m["content"]) "}"
        return s "]"
    }

    ; Request body for one job. opts: maxWords (ghost) or maxTokens + multiline (actions).
    ; Built by hand: AHK has no boolean type (true/false are 1/0), so Json.Stringify would
    ; emit "stream":0, which llama.cpp rejects.
    static Body(route, messages, opts) {
        api := route["api"]
        n := opts.Has("maxTokens") ? opts["maxTokens"] : opts["maxWords"] * 2 + 8
        if api = "llamacpp" {
            s := '{"prompt":' Json.Quote(Model.ChatML(messages))
                . ',"n_predict":' n
                . ',"temperature":0.2,"cache_prompt":true,"stream":false'
            if opts.Has("plain") && opts["plain"]        ; old server: only the fields it always knew
                return s . ',"stop":["\n"]}'
            if opts.Has("multiline") && opts["multiline"]
                return s . ',"stop":["<|im_end|>","<|im_start|>"],"repeat_penalty":1.15,"repeat_last_n":512}'
            return s . ',"stop":["\n","\n\n","<|im_end|>","<|im_start|>"],"repeat_penalty":1.15,"repeat_last_n":512'
                . ',"dry_multiplier":1.5,"dry_base":1.75,"dry_allowed_length":1,"dry_penalty_last_n":1024}'
        }
        if api = "openai" {
            s := '{"messages":' Model.MessagesJson(messages) ',"max_tokens":' n ',"temperature":0.2,"stream":false'
            if route["model"] != ""
                s .= ',"model":' Json.Quote(route["model"])
            return s "}"
        }
        ; anthropic: system is a top-level field, and messages must start with a user turn
        sys := "", rest := []
        for m in messages {
            if m["role"] = "system"
                sys .= (sys = "" ? "" : "`n") m["content"]
            else
                rest.Push(m)
        }
        s := '{"model":' Json.Quote(route["model"]) ',"max_tokens":' n ',"temperature":0.2'
        if sys != ""
            s .= ',"system":' Json.Quote(sys)
        return s ',"messages":' Model.MessagesJson(rest) "}"
    }

    static Headers(route) {
        h := []
        if route["route"] = "key" {
            if route["api"] = "anthropic" {
                h.Push(["x-api-key", route["key"]])
                h.Push(["anthropic-version", "2023-06-01"])
            } else
                h.Push(["Authorization", "Bearer " route["key"]])
        }
        return h
    }

    ; Reply text + tokens/sec, per dialect. "" text when the shape is not what we asked for.
    static Parse(route, text) {
        try doc := Json.Parse(text)
        catch
            return Map("text", "", "tps", 0)
        if !(doc is Map)
            return Map("text", "", "tps", 0)
        if route["api"] = "llamacpp" {
            tps := 0
            if doc.Has("timings") && IsObject(doc["timings"]) && doc["timings"].Has("predicted_per_second")
                tps := doc["timings"]["predicted_per_second"]
            return Map("text", doc.Has("content") ? String(doc["content"]) : "", "tps", tps)
        }
        if route["api"] = "openai" {
            if doc.Has("choices") && doc["choices"] is Array && doc["choices"].Length {
                c := doc["choices"][1]
                if IsObject(c) && c.Has("message") && IsObject(c["message"]) && c["message"].Has("content")
                    return Map("text", String(c["message"]["content"]), "tps", 0)
            }
            return Map("text", "", "tps", 0)
        }
        if doc.Has("content") && doc["content"] is Array {
            for block in doc["content"]
                if IsObject(block) && block.Has("type") && block["type"] = "text" && block.Has("text")
                    return Map("text", String(block["text"]), "tps", 0)
        }
        return Map("text", "", "tps", 0)
    }

    ; The provider's own complaint, for the log (never the reply body in full).
    static ErrorText(text) {
        try doc := Json.Parse(text)
        catch
            return ""
        if !(doc is Map)
            return ""
        if doc.Has("error") {
            e := doc["error"]
            if IsObject(e) && e.Has("message")
                return String(e["message"])
            if !IsObject(e)
                return String(e)
        }
        if doc.Has("message")
            return String(doc["message"])
        return ""
    }
}

class AiClient {
    __New(cfg, onDone) {
        this.cfg := cfg
        this.onDone := onDone          ; onDone(id, text, ms, tps, info)
        this.reqId := 0
        this.pending := false
        this.sentAt := 0
        this.whr := ""
        this.lastError := ""
        this.plainSent := false
        this.job := ""
        this.pollMs := Min(200, Max(10, Integer(cfg["aiPollMs"])))
        this.pollFn := ObjBindMethod(this, "Poll")
    }

    ; Fire a job; any previous request is cancelled. Returns the request id, which the
    ; callback is given back so a stale reply can be dropped. Never throws.
    Request(job) {
        this.Cancel()
        this.reqId++
        this.job := job
        route := job["route"]
        if !route["ok"] {
            this.lastError := route["why"]
            id := this.reqId
            why := route["why"]
            r := route["route"]
            SetTimer(() => this.onDone.Call(id, "", 0, 0, Map("ok", 0, "error", why, "route", r, "api", "")), -1)
            return id
        }
        this.Send(route, job)
        return this.reqId
    }

    Send(route, job) {
        try {
            whr := ComObject("WinHttp.WinHttpRequest.5.1")
            whr.Open("POST", Model.Url(route), true)
            whr.SetTimeouts(this.cfg["aiTimeoutMs"], this.cfg["aiTimeoutMs"], this.cfg["aiTimeoutMs"], this.cfg["aiTimeoutMs"])
            whr.SetRequestHeader("Content-Type", "application/json")
            for h in Model.Headers(route)
                whr.SetRequestHeader(h[1], h[2])
            whr.Send(Model.Body(route, job["messages"], job["opts"]))
            this.whr := whr
            this.pending := true
            this.sentAt := A_TickCount
            SetTimer(this.pollFn, this.pollMs)
            return true
        } catch as e {
            this.pending := false
            this.lastError := Model.FriendlyError(e.Message)
            id := this.reqId, why := this.lastError
            r := route["route"], a := route["api"]
            SetTimer(() => this.onDone.Call(id, "", 0, 0, Map("ok", 0, "error", why, "route", r, "api", a)), -1)
            return false
        }
    }

    ; WinHTTP's own text is a hex code; say what it means in one line.
    static FriendlyError(msg) {
        if InStr(msg, "0x80072EFD") || InStr(msg, "0x80072EE7")
            return "nothing is listening on that address"
        if InStr(msg, "0x80072EE2") || InStr(msg, "0x80072AF9")
            return "the server did not answer in time"
        if InStr(msg, "0x800C0005")
            return "the address could not be resolved"
        return msg
    }

    Cancel() {
        SetTimer(this.pollFn, 0)
        if this.pending {
            try this.whr.Abort()
            this.pending := false
        }
        this.reqId++                 ; any in-flight response is now stale
    }

    Poll() {
        if !this.pending
            return SetTimer(this.pollFn, 0)
        if A_TickCount - this.sentAt > this.cfg["aiTimeoutMs"] {
            try this.whr.Abort()
            this.pending := false
            SetTimer(this.pollFn, 0)
            this.lastError := "timeout after " this.cfg["aiTimeoutMs"] " ms"
            id := this.reqId, why := this.lastError
            route := this.job["route"]
            return this.onDone.Call(id, "", this.cfg["aiTimeoutMs"], 0, Map("ok", 0, "error", why, "route", route["route"], "api", route["api"]))
        }
        done := false
        try done := this.whr.WaitForResponse(0)
        catch as e {
            this.pending := false
            SetTimer(this.pollFn, 0)
            ; A closed port and an unreachable host arrive here, not in Send's catch, so the hex
            ; code is translated here too: "poll: (0x80072EFD)" tells a person nothing.
            friendly := AiClient.FriendlyError(e.Message)
            this.lastError := friendly = e.Message ? "poll: " e.Message : friendly
            id := this.reqId, why := this.lastError
            route := this.job["route"]
            return this.onDone.Call(id, "", A_TickCount - this.sentAt, 0, Map("ok", 0, "error", why, "route", route["route"], "api", route["api"]))
        }
        if !done
            return
        this.pending := false
        SetTimer(this.pollFn, 0)
        ms := A_TickCount - this.sentAt
        route := this.job["route"]
        status := 0
        body := ""
        try {
            status := this.whr.Status
            body := this.whr.ResponseText
        } catch as e {
            this.lastError := "read: " e.Message
            return this.onDone.Call(this.reqId, "", ms, 0, Map("ok", 0, "error", this.lastError, "route", route["route"], "api", route["api"]))
        }
        if status = 400 && route["api"] = "llamacpp" && !this.plainSent {
            ; A llama-server too old for the sampler fields answers 400. Send the plain body
            ; once, so an old server degrades to a plain completion instead of nothing.
            this.plainSent := true
            this.job["opts"]["plain"] := 1
            return this.Send(route, this.job)
        }
        if status != 200 {
            detail := Model.ErrorText(body)
            if detail = ""
                detail := SubStr(StrReplace(StrReplace(body, "`n", " "), "`r", " "), 1, 160)
            this.lastError := "http " status (detail != "" ? " - " detail : "")
            return this.onDone.Call(this.reqId, "", ms, 0, Map("ok", 0, "error", this.lastError, "route", route["route"], "api", route["api"], "status", status))
        }
        r := Model.Parse(route, body)
        this.onDone.Call(this.reqId, r["text"], ms, r["tps"], Map("ok", 1, "route", route["route"], "api", route["api"], "status", status))
    }
}
