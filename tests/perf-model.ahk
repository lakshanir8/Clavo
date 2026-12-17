#Requires AutoHotkey v2.0
#SingleInstance Force
#Include ..\src\Json.ahk
#Include ..\src\Settings.ahk
#Include ..\src\AiGhost.ahk
#Include ..\src\Model.ahk
#Include ..\src\Actions.ahk
#Include _harness.ahk
; Latency of the model layer, measured rather than claimed.
;
;   AutoHotkey64.exe tests\perf-model.ahk [endpoint] [reps] [out.json]
;
; Every route and dialect is driven through the same request the engine sends, and the
; report is min / p50 / p95 / max request-to-reply in ms, plus the engine-only cost of
; building a request and cleaning a reply in microseconds.
;
; Deliberately synchronous: one request at a time, no timers and no callbacks, because a
; benchmark that can stall is worse than no benchmark. The engine's own client is async and
; adds 0..aiPollMs of detection lag on top of these numbers; that floor is stated in the
; report rather than measured here.
;
; Point it at bench\mock-model-server.py for the engine's overhead with no model, or at a
; live llama-server / provider for the whole path. Exit code 1 if any job failed.

endpoint := A_Args.Length >= 1 ? A_Args[1] : "http://127.0.0.1:8099"
reps := A_Args.Length >= 2 ? Integer(A_Args[2]) : 15
outPath := A_Args.Length >= 3 ? A_Args[3] : A_ScriptDir "\model-perf.json"
txtPath := RegExReplace(outPath, "\.json$", "") ".txt"
pollMs := 25

OnError((e, m) => (FileAppend("CRASH " e.Message " | " e.What " | line " e.Line "`n" e.Stack, "*", "UTF-8-RAW"),
    FileAppend("CRASH " e.Message " line " e.Line "`n", txtPath, "UTF-8"), ExitApp(3)))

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

Pct(sorted, p) => sorted.Length ? sorted[Max(1, Ceil(sorted.Length * p))] : 0

; AHK's Format has no {n,-width} alignment field, so pad by hand
PadR(s, n) => SubStr(String(s) "                                  ", 1, n)
PadL(s, n) => SubStr("                                  " String(s), -n)

; One blocking POST. Returns Map("ok","status","text","ms","error").
Post(route, body, timeoutMs := 30000) {
    t0 := QPC()
    try {
        whr := ComObject("WinHttp.WinHttpRequest.5.1")
        whr.Open("POST", Model.Url(route), false)
        whr.SetTimeouts(timeoutMs, timeoutMs, timeoutMs, timeoutMs)
        whr.SetRequestHeader("Content-Type", "application/json")
        for h in Model.Headers(route)
            whr.SetRequestHeader(h[1], h[2])
        whr.Send(body)
        ms := QPC() - t0
        status := whr.Status
        text := whr.ResponseText
        if status != 200 {
            detail := Model.ErrorText(text)
            if detail = ""
                detail := SubStr(StrReplace(text, "`n", " "), 1, 140)
            return Map("ok", 0, "status", status, "text", "", "ms", ms, "error", "http " status " - " detail)
        }
        return Map("ok", 1, "status", status, "text", text, "ms", ms, "error", "")
    } catch as e {
        return Map("ok", 0, "status", 0, "text", "", "ms", QPC() - t0, "error", AiClient.FriendlyError(e.Message))
    }
}

cfg := Settings.Defaults()
routeLocal := Map("route", "local", "ok", 1, "api", "llamacpp", "base", endpoint, "model", "", "key", "")
routeLocalOai := Map("route", "local", "ok", 1, "api", "openai", "base", endpoint, "model", "mock-local", "key", "")
routeKeyOai := Map("route", "key", "ok", 1, "api", "openai", "base", endpoint, "model", "mock", "key", "sk-mock")
routeKeyAnt := Map("route", "key", "ok", 1, "api", "anthropic", "base", endpoint, "model", "mock", "key", "sk-ant-mock")
ghostMsgs := Model.GhostMessages("", "The meeting has been moved to", 15)
actSpec := Actions.Spec("rewrite")
actMsgs := Actions.Messages(actSpec, "the meting has been moved to next friday so please update", Map("exe", "notepad.exe", "title", "Untitled"))
actOpts := Map("maxTokens", 120, "multiline", 1)

jobs := [
    Map("name", "ghost/local/llamacpp", "route", routeLocal, "messages", ghostMsgs, "opts", Map("maxWords", 15)),
    Map("name", "ghost/key/openai", "route", routeKeyOai, "messages", ghostMsgs, "opts", Map("maxWords", 15)),
    Map("name", "action/local/llamacpp", "route", routeLocal, "messages", actMsgs, "opts", actOpts),
    Map("name", "action/local/openai", "route", routeLocalOai, "messages", actMsgs, "opts", actOpts),
    Map("name", "action/key/anthropic", "route", routeKeyAnt, "messages", actMsgs, "opts", actOpts)
]

; --- engine-only cost, no socket -------------------------------------
n := 300
t0 := QPC()
loop n
    Model.Body(jobs[1]["route"], jobs[1]["messages"], jobs[1]["opts"])
buildUs := Round((QPC() - t0) * 1000 / n, 1)
t0 := QPC()
loop n
    Model.Parse(jobs[1]["route"], '{"content":"a reply from the model","timings":{"predicted_per_second":31.5}}')
parseUs := Round((QPC() - t0) * 1000 / n, 1)
t0 := QPC()
loop n
    Actions.Clean("Here is the rewritten text:`n`nThe meeting has been moved to Friday.", actSpec)
cleanUs := Round((QPC() - t0) * 1000 / n, 1)
t0 := QPC()
loop n
    Actions.Messages(actSpec, "the meting has been moved to next friday", Map("exe", "notepad.exe", "title", "Untitled"))
msgUs := Round((QPC() - t0) * 1000 / n, 1)

; --- one request at a time -------------------------------------------
rows := []
lines := "endpoint " endpoint " - " reps " reps per job`n"
failed := 0
for job in jobs {
    name := job["name"]
    route := job["route"]
    body := Model.Body(route, job["messages"], job["opts"])
    samples := []
    err := ""
    loop reps {
        r := Post(route, body)
        samples.Push(Round(r["ms"], 1))
        if !r["ok"] && err = ""
            err := r["error"]
        if r["ok"] {
            parsed := Model.Parse(route, r["text"])
            if Trim(parsed["text"]) = "" && err = ""
                err := "reply carried no text"
        }
    }
    s := Sort(samples)
    row := Map("job", name, "n", s.Length, "min", s.Length ? s[1] : 0, "p50", Pct(s, 0.50),
        "p95", Pct(s, 0.95), "max", s.Length ? s[s.Length] : 0, "error", err)
    rows.Push(row)
    lines .= PadR(name, 24) " n=" PadL(row["n"], 2) " min " PadL(row["min"], 7) " p50 " PadL(row["p50"], 7)
        . " p95 " PadL(row["p95"], 7) " max " PadL(row["max"], 7) " ms"
    if err != "" {
        lines .= "  ERROR " err
        failed++
    }
    lines .= "`n"
    Say(PadR(name, 24) " p50 " PadL(row["p50"], 7) " ms" (err != "" ? "  ERROR " err : ""))
}
lines .= "`nengine only (no socket): build body " buildUs " us, parse reply " parseUs " us, build action " msgUs " us, clean reply " cleanUs " us`n"
lines .= "the engine's async client adds 0.." pollMs " ms of detection lag on top of these numbers`n"
lines .= "failed=" failed "`n"
FileAppend(lines, txtPath, "UTF-8")
FileAppend(Json.Stringify(Map("endpoint", endpoint, "reps", reps, "pollMs", pollMs, "jobs", rows,
    "pure", Map("buildBodyUs", buildUs, "parseReplyUs", parseUs, "buildActionUs", msgUs, "cleanReplyUs", cleanUs),
    "failed", failed), "  ") "`n", outPath, "UTF-8")
Say("failed=" failed)
ExitApp(failed ? 1 : 0)
