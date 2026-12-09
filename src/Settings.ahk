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
        return s
    }
}
