#Requires AutoHotkey v2.0
; User settings with defaults. Unknown keys are ignored, bad types fall back to defaults.

class Settings {
    static loadError := ""

    static Defaults() => Map(
        "minChars", 2,
        "maxResults", 5,
        "triggerMode", "always",      ; "always" = as you type, "prefix" = only after triggerPrefix
        "triggerPrefix", ";",
        "focusMode", "popup",          ; typing/search bar focused: "off" | "popup" (top notes) | "ghost" (inline suggestion)
        "ghostSource", "notes",        ; ghost focus mode: "notes" (top note) | "ai" (model, see modelRoute)
        "modelRoute", "local",          ; "local" (a model on this machine, loopback only) | "key" (the user's own API key)
        "localApi", "llamacpp",         ; local dialect: "llamacpp" (/completion) | "openai" (/v1/chat/completions: Ollama, LM Studio)
        "localModel", "",               ; model name for the "openai" local dialect; llama.cpp ignores it
        "keyApi", "openai",             ; key dialect: "openai" (/v1/chat/completions) | "anthropic" (/v1/messages)
        "keyBase", "https://api.openai.com",
        "keyModel", "",                 ; required by the key route; never guessed
        "aiPollMs", 25,                  ; response poll interval: lower = less lag, more wakeups
        "aiEndpoint", "http://127.0.0.1:8089",  ; local route base URL (loopback only, enforced)
        "aiMaxWords", 15,               ; ghost length cap
        "aiDebounceMs", 500,            ; pause after the last keystroke before asking the model
        "aiTimeoutMs", 9000,            ; give up on a slow completion
        "aiContextChars", 1200,         ; field text fed to the model (kept in memory, never logged)
        "theme", "auto",              ; auto | light | dark
        "pauseHotkey", "^!p",
        "skipPasswordFields", 1,
        "clipboardRestoreMs", 450,
        "excludeApps", ["keepass.exe", "keepassxc.exe", "1password.exe", "bitwarden.exe", "lastpass.exe"],
        "actionsEnabled", 1,           ; in-place actions (rewrite/expand/shorten/fill) on or off
        "actionRewrite", "^!r",        ; act on the selection: same meaning, better words
        "actionExpand", "^!e",         ; continue the selection, or the text at the caret
        "actionShorten", "^!s",        ; cut words, keep every fact
        "actionFill", "^!f",           ; write the field the user is in
        "actionUndo", "^!z",           ; put back what was there before the last action
        "actionMaxChars", 6000,        ; never read or rewrite more than this in one go
        "logFile", "",               ; JSON-lines event log (used by tests and the UI bridge)
        "headless", 0                ; 1 = no native popup, emit events on stdout, accept commands
    )

    static Load(path) {
        s := Settings.Defaults()
        if !FileExist(path) {
            FileAppend(Json.Stringify(s) "`n", path, "UTF-8")
            return s
        }
        try doc := Json.Parse(FileRead(path, "UTF-8"))
        catch as e {                      ; a hand-edited, broken file must not stop the app: run on defaults, keep the file
            Settings.loadError := e.Message
            return s
        }
        if !(doc is Map) {
            Settings.loadError := "settings.json must contain a JSON object"
            return s
        }
        for k, def in s {
            if !doc.Has(k)
                continue
            v := doc[k]
            if (def is Number) && (v is Number)
                s[k] := v
            else if (def is String) && (v is String)
                s[k] := v
            else if (def is Array) && (v is Array)
                s[k] := v
        }
        s["minChars"] := Max(1, Integer(s["minChars"]))
        s["maxResults"] := Min(10, Max(1, Integer(s["maxResults"])))
        if s["focusMode"] != "off" && s["focusMode"] != "popup" && s["focusMode"] != "ghost"
            s["focusMode"] := "off"                        ; unknown value: feature stays off
        if s["ghostSource"] != "notes" && s["ghostSource"] != "ai"
            s["ghostSource"] := "notes"
        if s["modelRoute"] != "local" && s["modelRoute"] != "key"
            s["modelRoute"] := "local"
        if s["localApi"] != "llamacpp" && s["localApi"] != "openai"
            s["localApi"] := "llamacpp"
        if s["keyApi"] != "openai" && s["keyApi"] != "anthropic"
            s["keyApi"] := "openai"
        s["aiPollMs"] := Min(200, Max(10, Integer(s["aiPollMs"])))
        s["actionsEnabled"] := s["actionsEnabled"] ? 1 : 0
        s["actionMaxChars"] := Min(20000, Max(200, Integer(s["actionMaxChars"])))
        s["aiMaxWords"] := Min(40, Max(3, Integer(s["aiMaxWords"])))
        s["aiDebounceMs"] := Min(5000, Max(100, Integer(s["aiDebounceMs"])))
        s["aiTimeoutMs"] := Min(30000, Max(1000, Integer(s["aiTimeoutMs"])))
        s["aiContextChars"] := Min(8000, Max(0, Integer(s["aiContextChars"])))
        return s
    }
}
