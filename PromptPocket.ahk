#Requires AutoHotkey v2.0
#SingleInstance Force
#Warn All, StdOut
#Warn LocalSameAsGlobal, Off
#Include src\Json.ahk
#Include src\Settings.ahk
#Include src\Sqlite.ahk
#Include src\Store.ahk
#Include src\Matcher.ahk
#Include src\Ranker.ahk
#Include src\Win.ahk
#Include src\Focus.ahk
#Include src\Presenter.ahk
#Include src\Engine.ahk
#Include src\AiGhost.ahk
#Include src\Model.ahk
#Include src\Actions.ahk
#Include src\Secret.ahk
; Clavo engine. Options:
;   --data <dir>    data folder (default %APPDATA%\PromptPocket)
;   --headless      no native popup; emit JSON events on stdout, accept commands via WM_COPYDATA
;   --search <q> [--app <exe>]   print ranked JSON results and exit (no typing hooks)
;   --key-status                 print whether a provider key is stored (never the key) and exit
;   --set-key-stdin              store a provider key read from stdin (DPAPI), print the result and exit
; Add nothing else to this file: logic belongs in src\.

Trace(m) {
    if EnvGet("PP_TRACE") != ""
        FileAppend(A_TickCount " " m "`n", EnvGet("PP_TRACE"), "UTF-8")
}
Trace("start args=" A_Args.Length)
DllCall("SetProcessDpiAwarenessContext", "Ptr", -4)
Trace("dpi done")
SetKeyDelay(-1)
SendMode("Input")

dataDir := A_AppData "\PromptPocket", headless := false, searchQ := "", appExe := "", nogui := false
keyStatus := false, setKeyStdin := false
i := 1
while i <= A_Args.Length {
    a := A_Args[i]
    if a = "--data" && i < A_Args.Length
        dataDir := A_Args[++i]
    else if a = "--nogui"
        nogui := true
    else if a = "--headless"
        headless := true
    else if a = "--key-status"
        keyStatus := true
    else if a = "--set-key-stdin"
        setKeyStdin := true
    else if a = "--search" && i < A_Args.Length
        searchQ := A_Args[++i]
    else if a = "--app" && i < A_Args.Length
        appExe := A_Args[++i]
    i++
}

Trace("args parsed")
ReportFatal(msg) {
    global dataDir, nogui, headless, searchQ
    try FileAppend(msg "`n", dataDir "\engine-error.log", "UTF-8")
    try FileAppend(msg "`n", "**", "UTF-8")
    if !(nogui || headless || searchQ != "")
        MsgBox(msg, "Clavo", 0x10)
}
OnError(OnFatal)
OnFatal(e, mode) {
    global nogui, headless
    ReportFatal("Unhandled error: " e.Message " (" e.What " line " e.Line ")`n" e.Stack)
    if (nogui || headless)
        ExitApp(3)      ; no dialog, and no exit code 0: an automated run has to see the death
    return 0            ; interactive: default handling, so the user gets a dialog to read
}

try {
    DirCreate(dataDir)
    cfg := Settings.Load(dataDir "\settings.json")
    if headless
        cfg["headless"] := 1
    nstore := Store(dataDir)
    Trace("settings ok")
    nstore.Load()
    Trace("store ok")
} catch as e {
    if (headless || nogui) {                 ; never block a headless/automated start on a dialog
        ReportFatal("Clavo could not start: " e.Message)
        ExitApp(2)
    }
    MsgBox("Clavo could not start:`n" e.Message, "Clavo", 0x10)
    ExitApp(2)
}

Trace("after init")

; Key management from a terminal, no window: nothing secret is ever passed on the command
; line, so the key arrives on stdin and the result printed carries sizes only.
if (keyStatus || setKeyStdin) {
    if setKeyStdin {
        k := Trim(FileRead("*", "UTF-8"))
        try {
            n := Secret.Set(dataDir, k)
            FileAppend(Json.Stringify(Map("ok", 1, "bytes", n, "store", "dpapi"), "", "") "`n", "*", "UTF-8-RAW")
        } catch as e {
            FileAppend(Json.Stringify(Map("ok", 0, "error", e.Message), "", "") "`n", "*", "UTF-8-RAW")
            ExitApp(1)
        }
    }
    st := Secret.Status(dataDir)
    FileAppend(Json.Stringify(Map("event", "key-status", "present", st["present"], "bytes", st["bytes"], "store", st["store"]), "", "") "`n", "*", "UTF-8-RAW")
    ExitApp(0)
}
if searchQ != "" {
    r := Ranker.Rank(nstore, searchQ, Map("exe", appExe, "title", appExe), cfg["maxResults"])
    FileAppend(Json.Stringify(r, "", "") "`n", "*", "UTF-8-RAW")
    ExitApp(0)
}

presenter := headless ? HeadlessPresenter((ev) => Engine.Stdout(Json.Stringify(ev, "", ""))) : NativePresenter(cfg)
eng := Engine(nstore, cfg, presenter)
; A presenter that cannot finish takes the whole engine with it, so its stages can be traced: the
; last stage announced is where it stopped. Off unless asked for, because it is several lines per
; render.
if !headless && EnvGet("CLAVO_TRACE_PRESENTER") != ""
    presenter.logger := (m) => eng.Log(Map("event", "presenter-trace", "step", m))
eng.settingsPath := dataDir "\settings.json"
eng.dataDir := dataDir
eng.keyValue := Secret.Get(dataDir)     ; DPAPI; "" when the key route is not in use
eng.StartFocusWatch()
eng.RegisterActionHotkeys()

; hidden window that receives UI commands (title "PromptPocketEngine")
cmdWin := Gui(, "PromptPocketEngine")
OnMessage(0x4A, OnCopyData)
OnCopyData(wParam, lParam, msg, hwnd) {
    global eng
    if hwnd != cmdWin.Hwnd
        return 0
    eng.Command(StrGet(NumGet(lParam, 2 * A_PtrSize, "Ptr"), "UTF-16"))
    return 1
}

; typed-text capture (never stored; only the current word buffer lives in memory)
ih := InputHook("V")
ih.NotifyNonText := true
ih.KeyOpt("{All}", "N")
ih.OnChar := (h, c) => eng.OnChar(c)
ih.OnKeyDown := OnKey
; The hook can end, and OnEnd restarts it, so there is a gap between the two. A chord that arrives
; in that gap is lost before any of the engine's gates can see it, and until now nothing recorded
; the gap at all. Both ends of it are journalled: a run that goes quiet can then say whether the
; hook was down in that window instead of leaving it to guesswork.
ih.OnEnd := (h, *) => RestartHook(h)
ih.Start()
eng.Log(Map("event", "hook-start", "after", "startup"))

RestartHook(h) {
    global ih, eng
    reason := ""
    try reason := String(h.EndReason)
    catch
        reason := "unknown"
    eng.Log(Map("event", "hook-end", "reason", reason))
    try ih.Start()
    catch as e
        return eng.Log(Map("event", "hook-start", "after", "failed", "error", e.Message))
    eng.Log(Map("event", "hook-start", "after", "restart"))
}

ChordDown(ch) {
    if ch["ctrl"] != (GetKeyState("Ctrl") ? true : false)
        return false
    if ch["alt"] != (GetKeyState("Alt") ? true : false)
        return false
    if ch["shift"] != (GetKeyState("Shift") ? true : false)
        return false
    if ch["win"] && !(GetKeyState("LWin") || GetKeyState("RWin"))
        return false
    return true
}

OnKey(h, vk, sc) {
    global eng
    ; While paused the registered hotkey is the only way back, and a hotkey that does not fire leaves
    ; the user with no route at all. The hook sees the same key, so it is the fallback route.
    if (eng.paused && IsObject(eng.pauseChord) && vk = eng.pauseChord["vk"] && ChordDown(eng.pauseChord)) {
        ; The registered hotkey fires within milliseconds of this same press. Give it that moment
        ; first, then resume from here if it did not: a pause with no route back is the trap.
        SetTimer(() => eng.ResumeIfStillPaused(), -150)
        return
    }
    if vk = 0x08 {
        eng.OnBackspace()
        return
    }
    ; modifiers alone, shift, Tab, arrows while popup visible are handled elsewhere
    if vk = 0x10 || vk = 0xA0 || vk = 0xA1 || vk = 0x11 || vk = 0xA2 || vk = 0xA3 || vk = 0x12 || vk = 0xA4 || vk = 0xA5 || vk = 0x14
        return
    if (vk = 0x09 || vk = 0x26 || vk = 0x28) && eng.visible
        return
    if vk = 0x20 || (vk >= 0x30 && vk <= 0x5A) || (vk >= 0x60 && vk <= 0x6F) || (vk >= 0xBA && vk <= 0xE2) {
        if GetKeyState("Ctrl") || GetKeyState("Alt") || GetKeyState("LWin") || GetKeyState("RWin")
            eng.Reset()
        return                                  ; text keys arrive through OnChar
    }
    eng.Reset()                              ; Enter, Esc, Home/End, Delete, F-keys, ...
}

Hotkey("~LButton", (*) => eng.Reset())   ; Hotkey() keeps the auto-execute section running
Hotkey("~RButton", (*) => eng.Reset())

HotKeyAct(name, fn) => (*) => (eng.Log(Map("event", "hotkey", "key", name, "visible", eng.visible)), fn())
HotIf((*) => eng.visible)
Hotkey("$Tab", HotKeyAct("Tab", () => eng.Accept()))
Hotkey("$+Tab", HotKeyAct("Shift+Tab", () => eng.Accept()))
Hotkey("$Down", HotKeyAct("Down", () => eng.Move(1)))
Hotkey("$Up", HotKeyAct("Up", () => eng.Move(-1)))
Hotkey("$Esc", HotKeyAct("Esc", () => eng.Dismiss()))
HotIf()

try Hotkey(cfg["pauseHotkey"], (*) => eng.HotkeyToggle())


if !headless {
    A_TrayMenu.Delete()
    A_TrayMenu.Add("Pause / resume", (*) => eng.TogglePause())
    A_TrayMenu.Add("Quit", (*) => ExitApp())
    A_IconTip := "Clavo"
}
if Settings.loadError != ""
    eng.Log(Map("event", "error", "message", "settings.json ignored, using defaults: " Settings.loadError))
OnExit((*) => (Win.RestoreClipboard(), nstore.Close()))
eng.Log(Map("event", "ready", "notes", nstore.count, "version", "0.1.0"))
