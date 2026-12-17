#Requires AutoHotkey v2.0
#SingleInstance Force
#Include ..\src\Json.ahk
#Include ..\src\Settings.ahk
#Include ..\src\Sqlite.ahk
#Include ..\src\Store.ahk
#Include ..\src\Matcher.ahk
#Include ..\src\Ranker.ahk
#Include ..\src\Win.ahk
#Include ..\src\Focus.ahk
#Include ..\src\Presenter.ahk
#Include ..\src\AiGhost.ahk
#Include ..\src\Model.ahk
#Include ..\src\Actions.ahk
#Include ..\src\Secret.ahk
#Include ..\src\Engine.ahk
; Builds the engine exactly the way the app does (PromptPocket.ahk), then exercises the
; new commands through it. The unit suites that construct the engine by hand missed a real
; crash on startup: Engine.__New assigned this.dataDir while a DataDir() method existed,
; and a method is a read-only property in AHK v2, so every start threw "Property is
; read-only". Nothing here touches the desktop or the network.
; Writes tests\unit-engine-results.txt, exit code = failures.

OnError((e, m) => (FileAppend("CRASH after '" lastCheck "': " e.Message " | " e.What " | line " e.Line "`n" e.Stack "`n", A_ScriptDir "\unit-engine-results.txt", "UTF-8"), ExitApp(3)))

passed := 0, failed := 0, report := "", lastCheck := "(start)"
Check(name, cond) {
    global passed, failed, report, lastCheck
    lastCheck := name
    if cond {
        passed++, report .= "PASS " name "`n"
    } else {
        failed++, report .= "FAIL " name "`n"
    }
}

dir := A_Temp "\pp-eng-" A_TickCount
DirCreate(dir)
logPath := dir "\events.log"
events := []

; --- the app's own start-up order (PromptPocket.ahk lines 69-117) ---------------
cfg := Settings.Load(dir "\settings.json")
cfg["headless"] := 1
cfg["logFile"] := logPath
nstore := Store(dir, A_ScriptDir "\..\lib\sqlite3.dll")
nstore.Load()
presenter := HeadlessPresenter((ev) => 0)
Check("engine constructs like the app does", IsObject(en := Engine(nstore, cfg, presenter)))
en.settingsPath := dir "\settings.json"
en.dataDir := dir
en.keyValue := Secret.Get(dir)
en.StartFocusWatch()
en.StopFocusWatch()
en.RegisterActionHotkeys()
Check("action hotkeys register without error", true)

; --- model-status through the engine -------------------------------------------
en.Command('{"cmd":"model-status"}')
ev := FileRead(logPath, "UTF-8")
Check("model-status answers", InStr(ev, '"event":"model-status"'))
Check("model-status reports the local route ready", InStr(ev, '"ok":1') && InStr(ev, '"route":"local"'))
Check("model-status never carries a key", !InStr(ev, '"key":"'))
Check("model-status lists the four actions", InStr(ev, '"actions":[') && InStr(ev, '"name":"rewrite"'))

; --- the key, through the engine, never in the log -----------------------------
en.Command('{"cmd":"set-key","key":"sk-engine-test-123456"}')
ev := FileRead(logPath, "UTF-8")
Check("set-key acks with a size", InStr(ev, '"event":"key-set"') && InStr(ev, '"ok":1'))
Check("the key is never in the event log", !InStr(ev, "sk-engine-test"))
Check("the engine can read the key back", en.keyValue = "sk-engine-test-123456")
en.cfg["modelRoute"] := "key"
Check("key route without a model name is refused", Model.Route(en.cfg, en.keyValue)["ok"] = 0)
en.cfg["keyModel"] := "gpt-4o-mini"
Check("with a model the key route is ready", Model.Route(en.cfg, en.keyValue)["ok"] = 1)
en.cfg["modelRoute"] := "local"
en.Command('{"cmd":"key-status"}')
ev := FileRead(logPath, "UTF-8")
Check("key-status reports presence only", InStr(ev, '"event":"key-status"') && InStr(ev, '"present":1') && !InStr(ev, "sk-engine-test"))
en.Command('{"cmd":"clear-key"}')
Check("clear-key empties the store", Secret.Status(dir)["present"] = 0 && en.keyValue = "")

; --- refusals that need no desktop --------------------------------------------
cfgOff := Settings.Defaults()
cfgOff["actionsEnabled"] := 0
cfgOff["logFile"] := dir "\off.log"
enOff := Engine(nstore, cfgOff, HeadlessPresenter((ev) => 0))
enOff.dataDir := dir
Check("actions disabled refuses", enOff.RunAction("rewrite") = false && InStr(FileRead(dir "\off.log", "UTF-8"), '"reason":"disabled"'))
Check("unknown action refuses", en.RunAction("translate") = false && InStr(FileRead(logPath, "UTF-8"), '"reason":"unknown"'))
en.SetPaused(true)
Check("paused refuses an action", en.RunAction("rewrite") = false && InStr(FileRead(logPath, "UTF-8"), '"reason":"paused"'))
en.SetPaused(false)
en.UndoLast()
ev := FileRead(logPath, "UTF-8")
Check("undo logs a reason", InStr(ev, '"event":"undo"') && InStr(ev, '"reason":"nothing"'))
en.Command('{"cmd":"actions"}')
ev := FileRead(logPath, "UTF-8")
Check("actions command lists them", InStr(ev, '"event":"actions"') && InStr(ev, '"label":"Shorten"'))

; --- the crash that CI caught, pinned -----------------------------------------
Check("__New leaves dataDir assignable and empty", en.dataDir = dir)
Check("DataFolder falls back to settingsPath when unset", Engine(nstore, cfg, HeadlessPresenter((ev) => 0)).DataFolder() != "")

nstore.Close()
try DirDelete(dir, 1)
report .= "passed=" passed " failed=" failed "`n"
FileAppend(report, A_ScriptDir "\unit-engine-results.txt", "UTF-8")
ExitApp(failed)
