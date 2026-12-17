#Requires AutoHotkey v2.0
#SingleInstance Force
#Include ..\src\Json.ahk
#Include ..\src\Settings.ahk
#Include ..\src\AiGhost.ahk
#Include ..\src\Model.ahk
#Include ..\src\Actions.ahk
; Latency of the model layer, measured rather than claimed.
;
;   AutoHotkey64.exe tests\perf-model.ahk [endpoint] [reps] [out.json]
;
; It drives the real client (src\Model.ahk AiClient) through every route and dialect,
; against whatever answers at the endpoint: bench\mock-model-server.py for the engine's
; own overhead with no model, or a live llama-server / provider for the whole path.
; Every job must come back with a reply or the run fails.
;
; Reported per job: min / p50 / p95 / max request-to-reply ms, and how much of that is
; the poll interval (aiPollMs), which is the floor the async client adds by design.
; Also reported: the cost of building a request and cleaning a reply, in microseconds.

endpoint := A_Args.Length >= 1 ? A_Args[1] : "http://127.0.0.1:8099"
reps := A_Args.Length >= 2 ? Integer(A_Args[2]) : 15
outPath := A_Args.Length >= 3 ? A_Args[3] : A_ScriptDir "\model-perf.json"
txtPath := RegExReplace(outPath, "\.json$", "") ".txt"

QPC() {
    static f := 0
    if !f {
        DllCall("QueryPerformanceFrequency", "Int64*", &fr := 0)
        f := fr
    }
    DllCall("QueryPerformanceCounter", "Int64*", &c := 0)
    return c * 1000 / f
}

Sort(a) {
    out := a.Clone()
    loop out.Length - 1 {
        i := A_Index + 1
        v := out[i]
        j := i - 1
        while j >= 1 && out[j] > v {
            out[j + 1] := out[j]
            j--
        }
        out[j + 1] := v
    }
    return out
}

Pct(sorted, p) {
    if !sorted.Length
        return 0
    idx := Max(1, Ceil(sorted.Length * p))
    return sorted[idx]
}

class Perf {
    __New(endpoint, reps, outPath, txtPath) {
        this.reps := reps
        this.outPath := outPath
        this.txtPath := txtPath
        this.errors := Map()
        this.samples := Map()
        this.pure := Map()
        cfg := Settings.Defaults()
        cfg["aiPollMs"] := 25
        cfg["aiTimeoutMs"] := 30000
        this.pollMs := cfg["aiPollMs"]
        this.cfg := cfg
        this.client := AiClient(cfg, ObjBindMethod(this, "OnDone"))
        routeLocal := Map("route", "local", "ok", 1, "api", "llamacpp", "base", endpoint, "model", "", "key", "")
        localOai := Map("route", "local", "ok", 1, "api", "openai", "base", endpoint, "model", "mock", "key", "")
        keyOai := Map("route", "key", "ok", 1, "api", "openai", "base", endpoint, "model", "mock", "key", "sk-mock")
        keyAnt := Map("route", "key", "ok", 1, "api", "anthropic", "base", endpoint, "model", "mock", "key", "sk-ant-mock")
        ghostMsgs := Model.GhostMessages("", "The meeting has been moved to", 15)
        actMsgs := Actions.Messages(Actions.Spec("rewrite"), "the meting has been moved to next friday so please update", Map("exe", "notepad.exe", "title", "Untitled"))
        this.jobs := [
            Map("name", "ghost/local/llamacpp", "kind", "ghost", "route", routeLocal, "messages", ghostMsgs, "opts", Map("maxWords", 15)),
            Map("name", "ghost/key/openai", "kind", "ghost", "route", keyOai, "messages", ghostMsgs, "opts", Map("maxWords", 15)),
            Map("name", "action/local/llamacpp", "kind", "action", "route", routeLocal, "messages", actMsgs, "opts", Map("maxTokens", 120, "multiline", 1)),
            Map("name", "action/local/openai", "kind", "action", "route", localOai, "messages", actMsgs, "opts", Map("maxTokens", 120, "multiline", 1)),
            Map("name", "action/key/anthropic", "kind", "action", "route", keyAnt, "messages", actMsgs, "opts", Map("maxTokens", 120, "multiline", 1))
        ]
    }

    Run() {
        ; pure costs first: they are the part of the latency that is ours alone
        n := 300
        t0 := QPC()
        loop n
            Model.Body(this.jobs[1]["route"], this.jobs[1]["messages"], this.jobs[1]["opts"])
        this.pure["buildBodyUs"] := Round((QPC() - t0) * 1000 / n, 1)
        t0 := QPC()
        loop n
            Model.Parse(this.jobs[1]["route"], '{"content":"a reply from the model","timings":{"predicted_per_second":31.5}}')
        this.pure["parseReplyUs"] := Round((QPC() - t0) * 1000 / n, 1)
        spec := Actions.Spec("rewrite")
        t0 := QPC()
        loop n
            Actions.Clean("Here is the rewritten text:`n`nThe meeting has been moved to Friday.", spec)
        this.pure["cleanReplyUs"] := Round((QPC() - t0) * 1000 / n, 1)
        t0 := QPC()
        loop n
            Actions.Messages(spec, "the meting has been moved to next friday", Map("exe", "notepad.exe", "title", "Untitled"))
        this.pure["buildActionUs"] := Round((QPC() - t0) * 1000 / n, 1)

        this.i := 1, this.rep := 0
        for job in this.jobs
            this.samples[job["name"]] := []
        this.Next()
    }

    Next() {
        if this.i > this.jobs.Length
            return this.Finish()
        job := this.jobs[this.i]
        if this.rep >= this.reps {
            this.i++
            this.rep := 0
            return SetTimer(() => this.Next(), -1)
        }
        this.rep++
        this.t0 := QPC()
        this.client.Request(job)
    }

    OnDone(id, text, ms, tps, info) {
        job := this.jobs[this.i]
        name := job["name"]
        this.samples[name].Push(Round(QPC() - this.t0, 1))
        if !info["ok"] && !this.errors.Has(name)
            this.errors[name] := info["error"]
        if info["ok"] && Trim(text) = "" && !this.errors.Has(name)
            this.errors[name] := "empty reply"
        SetTimer(() => this.Next(), -1)
    }

    Finish() {
        rows := [], lines := "", failed := 0
        lines .= "endpoint " this.endpoint " - " this.reps " reps per job, poll " this.pollMs " ms`n"
        for job in this.jobs {
            name := job["name"]
            s := Sort(this.samples[name])
            row := Map("job", name, "n", s.Length,
                "min", s.Length ? s[1] : 0,
                "p50", Pct(s, 0.50),
                "p95", Pct(s, 0.95),
                "max", s.Length ? s[s.Length] : 0,
                "error", this.errors.Has(name) ? this.errors[name] : "")
            rows.Push(row)
            lines .= Format("{1,-26} n={2:2} min {3,7} p50 {4,7} p95 {5,7} max {6,7} ms", name, row["n"], row["min"], row["p50"], row["p95"], row["max"])
            if row["error"] != "" {
                lines .= "  ERROR " row["error"]
                failed++
            }
            lines .= "`n"
        }
        lines .= "`nengine only (no socket): build body " this.pure["buildBodyUs"] " us, parse reply "
            . this.pure["parseReplyUs"] " us, build action " this.pure["buildActionUs"] " us, clean reply " this.pure["cleanReplyUs"] " us`n"
        lines .= "the async client adds 0.." this.pollMs " ms of detection lag on top of the server's own time`n"
        lines .= "failed=" failed "`n"
        FileAppend(lines, this.txtPath, "UTF-8")
        FileAppend(Json.Stringify(Map("endpoint", this.endpoint, "reps", this.reps, "pollMs", this.pollMs,
            "jobs", rows, "pure", this.pure, "failed", failed), "  ") "`n", this.outPath, "UTF-8")
        ExitApp(failed ? 1 : 0)
    }
}

p := Perf(endpoint, reps, outPath, txtPath)
p.endpoint := endpoint
p.Run()
