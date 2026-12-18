#Requires AutoHotkey v2.0
#SingleInstance Force
#Include ..\src\Json.ahk
#Include ..\src\Settings.ahk
#Include ..\src\AiGhost.ahk
#Include ..\src\Model.ahk
#Include ..\src\Actions.ahk
#Include ..\src\Secret.ahk
#Include _harness.ahk
; Unit tests for the model layer (two routes), the in-place actions and the key store.
; Writes tests\unit-model-results.txt, exit code = failures. Nothing here opens a socket.
Harness(A_ScriptDir "\unit-model-results.txt")

cfg := Settings.Defaults()

; --- routes: two and no third ---------------------------------------
Check("default route is local", cfg["modelRoute"] = "local")
Check("default local api is llamacpp", cfg["localApi"] = "llamacpp")
Check("loopback 127.0.0.1", Model.IsLoopback("http://127.0.0.1:8089"))
Check("loopback localhost", Model.IsLoopback("http://localhost:11434"))
Check("loopback ipv6", Model.IsLoopback("http://[::1]:8089"))
Check("loopback rejects a lan address", !Model.IsLoopback("http://192.168.1.9:8089"))
Check("loopback rejects a public name", !Model.IsLoopback("https://api.openai.com"))
Check("loopback rejects a lookalike host", !Model.IsLoopback("http://127.0.0.1.evil.test:80"))
Check("loopback rejects no scheme", !Model.IsLoopback("127.0.0.1:8089"))

r := Model.Route(cfg)
Check("local route ok by default", r["ok"] = 1 && r["route"] = "local" && r["api"] = "llamacpp")
Check("local route carries no key", r["key"] = "")

cfgBad := Settings.Defaults()
cfgBad["aiEndpoint"] := "http://192.168.1.9:8089"
r := Model.Route(cfgBad)
Check("local route refuses a non-loopback endpoint", r["ok"] = 0 && InStr(r["why"], "loopback"))
cfgBad := Settings.Defaults()
cfgBad["aiEndpoint"] := ""
Check("local route refuses an empty endpoint", Model.Route(cfgBad)["ok"] = 0)
cfgOllama := Settings.Defaults()
cfgOllama["localApi"] := "openai"
cfgOllama["localModel"] := "qwen2.5:1.5b"
r := Model.Route(cfgOllama)
Check("local openai dialect (Ollama) ok", r["ok"] = 1 && r["api"] = "openai" && r["model"] = "qwen2.5:1.5b")

cfgKey := Settings.Defaults()
cfgKey["modelRoute"] := "key"
Check("key route without a key is refused", Model.Route(cfgKey)["ok"] = 0 && InStr(Model.Route(cfgKey)["why"], "key"))
cfgKey["keyModel"] := "gpt-4o-mini"
Check("key route without a stored key is refused", Model.Route(cfgKey)["ok"] = 0 && InStr(Model.Route(cfgKey)["why"], "no API key"))
r := Model.Route(cfgKey, "sk-test-123")
Check("key route ok with a model and a key", r["ok"] = 1 && r["api"] = "openai" && r["route"] = "key")
cfgKey["keyApi"] := "anthropic"
cfgKey["keyBase"] := "https://api.anthropic.com"
r := Model.Route(cfgKey, "sk-ant-test")
Check("anthropic dialect selected", r["ok"] = 1 && r["api"] = "anthropic")
cfgKey["keyModel"] := ""
Check("key route refuses an unset model", Model.Route(cfgKey, "k")["ok"] = 0)
cfgKey["keyModel"] := "claude-3-5-haiku-latest"
cfgKey["keyBase"] := "not a url"
Check("key route refuses a bad base", Model.Route(cfgKey, "k")["ok"] = 0)

; --- urls -----------------------------------------------------------
rLocal := Map("route", "local", "ok", 1, "api", "llamacpp", "base", "http://127.0.0.1:8089", "model", "", "key", "")
Check("llamacpp url is /completion", Model.Url(rLocal) = "http://127.0.0.1:8089/completion")
rOai := Map("route", "key", "ok", 1, "api", "openai", "base", "https://api.openai.com", "model", "m", "key", "k")
Check("openai url adds /v1", Model.Url(rOai) = "https://api.openai.com/v1/chat/completions")
rOaiV1 := Map("route", "key", "ok", 1, "api", "openai", "base", "https://openrouter.ai/api/v1", "model", "m", "key", "k")
Check("openai url keeps an existing /v1", Model.Url(rOaiV1) = "https://openrouter.ai/api/v1/chat/completions")
rAnt := Map("route", "key", "ok", 1, "api", "anthropic", "base", "https://api.anthropic.com", "model", "m", "key", "k")
Check("anthropic url is /v1/messages", Model.Url(rAnt) = "https://api.anthropic.com/v1/messages")

; --- headers: the key goes only where it belongs ----------------------
h := Model.Headers(rLocal)
Check("local route sends no credential header", h.Length = 0)
h := Model.Headers(rOai)
Check("openai route sends a bearer token", h.Length = 1 && h[1][1] = "Authorization" && h[1][2] = "Bearer k")
h := Model.Headers(rAnt)
Check("anthropic route sends x-api-key and a version", h.Length = 2 && h[1][1] = "x-api-key" && h[2][1] = "anthropic-version")

; --- the ghost prompt is byte-identical to the measured one -----------
expected := "<|im_start|>system`n"
    . "You continue text the user is still typing. Write NEW words that follow on from the last word they typed. "
    . "Never repeat the text so far or the context: the reader has already read those words. At most 15 words, one line, no labels, no quotes, no explanation."
    . "<|im_end|>`n"
    . "<|im_start|>user`nContext: The courier collects the samples on Monday.`nText so far: I have packed everything and<|im_end|>`n"
    . "<|im_start|>assistant`nwill send you the tracking number once it is picked up.<|im_end|>`n"
    . "<|im_start|>user`nText so far: Grocery list: coffee, milk,<|im_end|>`n"
    . "<|im_start|>assistant`neggs, bread and the oat flour Ravi likes.<|im_end|>`n"
    . "<|im_start|>user`nContext: post about pricing`nText so far: The meeting has been moved to<|im_end|>`n"
    . "<|im_start|>assistant`n"
Check("ghost prompt is the measured ChatML, byte for byte", AiGhost.BuildPrompt("post about pricing", "The meeting has been moved to", 15) = expected)
Check("ghost prompt renders from the same messages", Model.ChatML(Model.GhostMessages("post about pricing", "The meeting has been moved to", 15)) = expected)

; --- bodies ---------------------------------------------------------
opts := Map("maxWords", 15)
b := Model.Body(rLocal, AiGhost.Messages("", "hi", 15), opts)
Check("llamacpp body has a prompt", InStr(b, '"prompt":"<|im_start|>system'))
Check("llamacpp body sends a literal false for stream", InStr(b, '"stream":false'))
Check("llamacpp body has n_predict from maxWords", InStr(b, '"n_predict":38'))
Check("llamacpp body has no model field", !InStr(b, '"model"'))
d := Json.Parse(b)
Check("llamacpp body parses", d is Map && d.Has("prompt") && d.Has("stop"))

b := Model.Body(rLocal, [Map("role", "user", "content", "x")], Map("maxTokens", 100, "multiline", 1))
Check("multiline body allows newlines", !InStr(b, '"\n"') && InStr(b, '"n_predict":100'))
b := Model.Body(rLocal, [Map("role", "user", "content", "x")], Map("maxTokens", 100, "plain", 1))
Check("plain fallback body is minimal", InStr(b, '"stop":["\n"]') && !InStr(b, "dry_multiplier"))

b := Model.Body(rOai, [Map("role", "system", "content", "s"), Map("role", "user", "content", "u")], Map("maxTokens", 50))
d := Json.Parse(b)
Check("openai body is messages + max_tokens", d["messages"].Length = 2 && d["max_tokens"] = 50 && d["messages"][1]["role"] = "system")
Check("openai body has the model", d["model"] = "m")

b := Model.Body(rAnt, [Map("role", "system", "content", "sys"), Map("role", "user", "content", "u")], Map("maxTokens", 50))
d := Json.Parse(b)
Check("anthropic body lifts system out of messages", d["system"] = "sys" && d["messages"].Length = 1 && d["messages"][1]["role"] = "user")

; --- replies --------------------------------------------------------
r := Model.Parse(rLocal, '{"content":" will send it","timings":{"predicted_per_second":31.5}}')
Check("llamacpp reply", r["text"] = " will send it" && r["tps"] = 31.5)
r := Model.Parse(rOai, '{"choices":[{"message":{"role":"assistant","content":"hello there"}}]}')
Check("openai reply", r["text"] = "hello there")
r := Model.Parse(rAnt, '{"content":[{"type":"text","text":"hello there"}]}')
Check("anthropic reply", r["text"] = "hello there")
Check("reply that is not json is empty", Model.Parse(rLocal, "nope")["text"] = "")
Check("reply of the wrong shape is empty", Model.Parse(rOai, '{"choices":[]}')["text"] = "")
Check("provider error text", Model.ErrorText('{"error":{"message":"bad key"}}') = "bad key")
Check("provider error text, plain", Model.ErrorText('{"message":"nope"}') = "nope")
Check("error text of junk is empty", Model.ErrorText("oops") = "")
; The transport's own text is a hex code; a person gets a sentence instead.
Check("a closed port is named", AiClient.FriendlyError("(0x80072EFD)") = "nothing is listening on that address")
Check("an unknown host is named", AiClient.FriendlyError("(0x80072EE7)") = "nothing is listening on that address")
Check("a timeout is named", AiClient.FriendlyError("(0x80072EE2)") = "the server did not answer in time")
Check("a name that will not resolve is named", AiClient.FriendlyError("(0x800C0005)") = "the address could not be resolved")
Check("an error we do not know is passed through", AiClient.FriendlyError("something else") = "something else")

; --- actions --------------------------------------------------------
Check("four actions", Actions.Names().Length = 4)
Check("unknown action throws", Throws(() => Actions.Spec("translate")))
Check("list describes every action", Actions.List().Length = 4 && Actions.List()[1].Has("label"))
Check("rewrite needs a selection", Actions.Spec("rewrite")["needs"] = "selection")
Check("expand appends", Actions.Spec("expand")["mode"] = "append")
Check("fill is one line", Actions.Spec("fill")["multiline"] = 0)

m := Actions.Messages(Actions.Spec("rewrite"), "the meting was moved", Map("exe", "notepad.exe", "title", "Untitled"))
Check("rewrite messages carry the text", InStr(m[2]["content"], "the meting was moved"))
Check("rewrite messages name the field", InStr(m[2]["content"], "notepad.exe"))
Check("rewrite has a system turn", m[1]["role"] = "system" && InStr(m[1]["content"], "Reply with the replacement text only"))
m := Actions.Messages(Actions.Spec("fill"), "", Map("exe", "chrome.exe", "title", "Subject", "instruction", "reply about the invoice"))
Check("fill carries the instruction", InStr(m[2]["content"], "reply about the invoice"))
Check("fill names the field", InStr(m[2]["content"], "Subject"))
m := Actions.Messages(Actions.Spec("expand"), "we shipped the build and", "")
Check("expand carries the text so far", InStr(m[2]["content"], "we shipped the build and"))

Check("word count", Actions.WordCount("  a  b   c ") = 3)
Check("word cap grows a rewrite", Actions.WordCap(Actions.Spec("rewrite"), "one two three four five six seven eight") = 12)
Check("word cap for shorten", Actions.WordCap(Actions.Spec("shorten"), "one two three four five six seven eight nine ten") = 8)
Check("word cap for expand", Actions.WordCap(Actions.Spec("expand"), "x") = 60)
Check("cap words truncates", Actions.CapWords("a b c d e", 3) = "a b c")
Check("cap words leaves short text", Actions.CapWords("a b", 3) = "a b")

s := Actions.Spec("rewrite")
fence := Chr(96) Chr(96) Chr(96)
Check("clean strips a fence", Actions.Clean(fence "text`nThe meeting moved.`n" fence, s) = "The meeting moved.")
Check("clean strips a preamble", Actions.Clean("Here is the rewritten text:`n`nThe meeting moved.", s) = "The meeting moved.")
Check("clean strips a label", Actions.Clean("Rewritten: The meeting moved.", s) = "The meeting moved.")
Check("clean strips wrapping quotes", Actions.Clean(Chr(34) "The meeting moved." Chr(34), s) = "The meeting moved.")
Check("clean keeps paragraphs in a multiline action", Actions.Clean("One.`n`nTwo.", s) = "One.`n`nTwo.")
Check("clean collapses blank runs", Actions.Clean("One.`n`n`n`nTwo.", s) = "One.`n`nTwo.")
Check("clean flattens a one-line action", Actions.Clean("Subject:`n`nInvoice 42", Actions.Spec("fill")) = "Subject: Invoice 42")
Check("clean of empty is empty", Actions.Clean("   ", s) = "")

p := Actions.Apply(Actions.Spec("rewrite"), "selection", "old text", "new text")
Check("replace pastes the reply over the selection", p["text"] = "new text" && p["erase"] = 0)
p := Actions.Apply(Actions.Spec("expand"), "selection", "We shipped", "and it works.")
Check("expand over a selection keeps the original", p["text"] = "We shipped and it works.")
p := Actions.Apply(Actions.Spec("expand"), "none", "", "It works.")
Check("expand at the caret pastes the continuation", p["text"] = "It works.")

; --- the key store --------------------------------------------------
dirK := A_Temp "\pp-key-" A_TickCount
DirCreate(dirK)
Check("no key before one is stored", Secret.Status(dirK)["present"] = 0 && Secret.Get(dirK) = "")
keyText := "sk-live-" Chr(0xE9) "test-0123456789"
n := Secret.Set(dirK, keyText)
Check("stored key reports a protected size", n > StrLen(keyText) && Secret.Status(dirK)["present"] = 1)
Check("key round trips through DPAPI", Secret.Get(dirK) = keyText)
raw := FileOpen(Secret.Path(dirK), "r", "UTF-8-RAW")
size := raw.Length
buf := Buffer(size, 0)
raw.RawRead(buf, size)
raw.Close()
bytes := ""
loop Min(size, 4096)
    bytes .= Chr(NumGet(buf, A_Index - 1, "UChar"))
Check("the key is not on disk in the clear", !InStr(bytes, "sk-live"))
Check("an empty key is refused", Throws(() => Secret.Set(dirK, "   ")))
Check("clear removes it", Secret.Clear(dirK) && Secret.Get(dirK) = "" && Secret.Status(dirK)["present"] = 0)
FileAppend("not a dpapi blob", Secret.Path(dirK), "UTF-8-RAW")
Check("a corrupted secret reads as no key, not a crash", Secret.Get(dirK) = "")
try DirDelete(dirK, 1)

; --- settings -------------------------------------------------------
dirS := A_Temp "\pp-settings-" A_TickCount
DirCreate(dirS)
cfgS := Settings.Load(dirS "\settings.json")
Check("new keys have defaults", cfgS["aiPollMs"] = 25 && cfgS["actionsEnabled"] = 1 && cfgS["actionMaxChars"] = 6000)
Check("action hotkeys have defaults", cfgS["actionRewrite"] = "^!r" && cfgS["actionUndo"] = "^!z")
FileDelete(dirS "\settings.json")
FileAppend('{"modelRoute":"cloud","localApi":"bogus","keyApi":"x","aiPollMs":5,"actionMaxChars":1,"actionsEnabled":0,"keyModel":"m"}', dirS "\settings.json", "UTF-8")
cfgS := Settings.Load(dirS "\settings.json")
Check("unknown route falls back to local", cfgS["modelRoute"] = "local")
Check("unknown local api falls back to llamacpp", cfgS["localApi"] = "llamacpp")
Check("unknown key api falls back to openai", cfgS["keyApi"] = "openai")
Check("poll interval is clamped up", cfgS["aiPollMs"] = 10)
Check("action char cap is clamped up", cfgS["actionMaxChars"] = 200)
Check("actions can be switched off", cfgS["actionsEnabled"] = 0)
Check("a string setting survives", cfgS["keyModel"] = "m")
try DirDelete(dirS, 1)

Done()
