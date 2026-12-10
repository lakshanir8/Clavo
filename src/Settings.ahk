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
        "ghostSource", "notes",        ; ghost focus mode: "notes" (top note) | "ai" (local model via llama.cpp server)
        "aiEndpoint", "http://127.0.0.1:8089",  ; llama-server base URL (local only)
        "aiMaxWords", 15,               ; ghost length cap
        "aiDebounceMs", 500,            ; pause after the last keystroke before asking the model
        "aiTimeoutMs", 9000,            ; give up on a slow completion
        "aiContextChars", 1200,         ; field text fed to the model (kept in memory, never logged)
        "theme", "auto",              ; auto | light | dark
        "pauseHotkey", "^!p",
        "skipPasswordFields", 1,
        "clipboardRestoreMs", 450,
        "excludeApps", ["keepass.exe", "keepassxc.exe", "1password.exe", "bitwarden.exe", "lastpass.exe"],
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
        s["aiMaxWords"] := Min(40, Max(3, Integer(s["aiMaxWords"])))
        s["aiDebounceMs"] := Min(5000, Max(100, Integer(s["aiDebounceMs"])))
        s["aiTimeoutMs"] := Min(30000, Max(1000, Integer(s["aiTimeoutMs"])))
        s["aiContextChars"] := Min(8000, Max(0, Integer(s["aiContextChars"])))
        return s
    }
}
