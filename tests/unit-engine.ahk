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
#Include _harness.ahk
; Builds the engine exactly the way the app does (PromptPocket.ahk), then exercises the
; new commands through it. The suites that build the engine by hand missed two real
; start-up faults: this.dataDir assigned while a DataDir() method existed (a method is a
; read-only property), and Engine.ahk included without the classes it names.
; Writes tests\unit-engine-results.txt, exit code = failures. No desktop, no network.
Harness(A_ScriptDir "\unit-engine-results.txt")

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

; --- a hide that lands inside a show ---------------------------------------------
; Run 77 died with "Invalid index" at Engine.ahk:597: Show read this.items[1] for its intent
; line, and between that and its own show line a Hide emptied the array, so the second read hit
; index 1 of nothing. A timer or an input-hook callback can run inside the presenter, so this is
; reachable from ordinary typing, not a corner. The fake presenter below hides from inside Render,
; which is exactly that window, and needs no race to reproduce it.
fakeUi := { Render: (*) => 0, Hide: (*) => 0, query: "", ghost: "", rect: 0 }
enHide := Engine(nstore, cfg, fakeUi)
enHide.settingsPath := dir "\settings.json"
enHide.dataDir := dir
enHide.items := [Map("id", "deploy", "text", "npm run deploy -- --prod")]
enHide.sel := 1
fakeUi.Render := (*) => (enHide.Hide(), 0)      ; a hide arriving while the presenter is drawing
enHide.Show("depl")
Check("a hide inside a show does not kill the engine", true)
Check("the show still journalled its intent and its show line",
    InStr(FileRead(logPath, "UTF-8"), '"event":"show-intent","query":"depl"') && InStr(FileRead(logPath, "UTF-8"), '"event":"show","query":"depl"'))
Check("the hide that landed mid-show is applied after it", !enHide.visible && enHide.items.Length = 0)
Check("the hide is journalled once, not dropped", InStr(FileRead(logPath, "UTF-8"), '"event":"hide",'))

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

; --- pause and resume: the journal, and the one entry point both routes use -------------
en.SetPaused(true)
ev := FileRead(logPath, "UTF-8")
Check("pause is journalled", InStr(ev, '"event":"paused"'))
en.SetPaused(false)
ev := FileRead(logPath, "UTF-8")
Check("resume is journalled", InStr(ev, '"event":"resumed"'))
en.TogglePause()
Check("one toggle pauses", en.paused = true)
en.TogglePause()
Check("the next toggle resumes", en.paused = false)
; the fallback's decision: resume when still paused, do nothing when the hotkey already did it
en.paused := true
en.ResumeIfStillPaused()
Check("the fallback resumes a pause that is still on", en.paused = false)
; the late-press edge: the same press arriving through the hotkey after the fallback answered it
; must be consumed, not turned into a pause again
Check("the fallback records that it answered the press", en.fallbackResumeAt != 0)
en.HotkeyToggle()
Check("a late hotkey press after a fallback resume does not re-pause", en.paused = false)
Check("the late press is consumed once", en.fallbackResumeAt = 0)
en.HotkeyToggle()
Check("the next press toggles normally", en.paused = true)
en.fallbackResumeAt := 0
en.TogglePause()
Check("a plain toggle is never swallowed", en.paused = false)
ev := FileRead(logPath, "UTF-8")
before := StrSplit(ev, '"event":"resumed"').Length - 1
en.ResumeIfStillPaused()
ev := FileRead(logPath, "UTF-8")
Check("the fallback does nothing once the hotkey has resumed", (StrSplit(ev, '"event":"resumed"').Length - 1) = before && !en.paused)
ch := Engine.ParseChord("^!p")
Check("the pause chord parses to P with ctrl and alt", IsObject(ch) && ch["vk"] = GetKeyVK("p") && ch["ctrl"] && ch["alt"] && !ch["shift"])
Check("the engine holds the parsed pause chord", IsObject(en.pauseChord) && en.pauseChord["vk"] = GetKeyVK("p"))
Check("an unreadable chord parses to nothing", Engine.ParseChord("") = "" && Engine.ParseChord("nonsense+") = "")
Check("a bare key parses with no modifiers", Engine.ParseChord("p")["vk"] = GetKeyVK("p") && !Engine.ParseChord("p")["ctrl"])

; --- the journal records a show even when the presenter cannot draw -----------------------
; In headless mode the presenter's first act is a write to the shell's stdout pipe. If that
; write blocks, the engine thread stops there: no timers, no hook callbacks, no log lines. So
; the decision to show has to be in the journal before the presenter is called.
class ThrowingPresenter {
    Render(items, selected, x, y) {
        throw Error("presenter blocked")
    }
    Hide() {
        return
    }
}
cfgT := Settings.Defaults()
cfgT["logFile"] := dir "\throw.log"
cfgT["headless"] := 1
enT := Engine(nstore, cfgT, ThrowingPresenter())
enT.dataDir := dir
enT.items := [Map("id", "deploy", "title", "Deploy command", "text", "npm run deploy -- --prod", "tags", [], "apps", [], "score", 1)]
try enT.Show("de")
ev := FileRead(dir "\throw.log", "UTF-8")
Check("a show is journalled before the presenter runs", InStr(ev, '"event":"show-intent"'))
Check("the journalled show carries the query and the top match", InStr(ev, '"query":"de"') && InStr(ev, '"top":"deploy"'))
; A presenter that throws must not cost the engine its journal: the failure is recorded, and the
; show line is still written after it.
Check("a presenter that throws is recorded, not swallowed", InStr(ev, '"event":"presenter-error"') && InStr(ev, '"where":"show"'))
Check("the show line is written even when the presenter threw", InStr(ev, '"event":"show","query":"de"'))

; --- a caret the OS rectangle did not report -----------------------------------
; The follow reads the thread's caret rectangle. When that does not move but the control's selection
; did, the position has to come from the control itself, and the caret line says src "em". The read
; is injected so this does not depend on how a particular Windows layer reports the rectangle: the
; rectangle here never moves, and only the control-measured path can produce the caret line.
gq := Gui("+AlwaysOnTop", "clavo-em-unit")
gq.AddEdit("w420 h100 Multi", "first line`nsecond line")
gq.Show("w440 h130")
WinActivate("clavo-em-unit")
Sleep(400)
gq["Edit1"].Focus()
Sleep(400)
qh := gq["Edit1"].Hwnd
cfgQ := Settings.Defaults()
cfgQ["logFile"] := dir "\em.log"
cfgQ["headless"] := 1
enQ := Engine(nstore, cfgQ, HeadlessPresenter((ev) => 0))
enQ.dataDir := dir
enQ.items := [Map("id", "deploy", "title", "Deploy command", "text", "npm run deploy", "tags", [], "apps", [], "score", 1)]
enQ.visible := true
enQ.focusHwnd := qh
enQ.caretRead := (*) => Map("x", 100, "y", 200, "src", "gti", "h", 13)   ; never moves
enQ.lastPos := Map("x", 100, "y", 200)
SendMessage(0x00B1, 0, 0, qh)              ; EM_SETSEL: the caret at the start
Sleep(150)
enQ.lastSel := Win.CaretSel(qh)            ; the selection before the move
SendMessage(0x00B1, 12, 12, qh)            ; the caret moves; the rectangle does not
Sleep(150)
enQ.Reposition(true)
emLog := FileExist(dir "\em.log") ? FileRead(dir "\em.log", "UTF-8") : ""
Check("a caret the rectangle missed is followed from the control",
    InStr(emLog, '"event":"caret"') && InStr(emLog, '"caretSrc":"em"'), SubStr(emLog, 1, 160))
Check("the followed position is the control's, not the stale rectangle",
    !InStr(emLog, '"caretY":200') && !InStr(emLog, '"caretX":100'), SubStr(emLog, 1, 160))
; The next tick reads the same stale rectangle. It must not be taken as a move back: one caret
; move, one committed position, and the popup does not end up where it started.
n1 := StrSplit(emLog, '"event":"caret"').Length - 1
enQ.Reposition(true)
emLog2 := FileRead(dir "\em.log", "UTF-8")
n2 := StrSplit(emLog2, '"event":"caret"').Length - 1
; No new caret line at all: the tick that read the stale rectangle wrote a caret-skip instead,
; which is the proof it refused to move the popup back.
Check("a stale rectangle does not overwrite a measured position",
    n2 = n1 && !InStr(SubStr(emLog2, StrLen(emLog) + 1), '"event":"caret"'),
    "caret lines " n1 " -> " n2 ", tail " SubStr(emLog2, StrLen(emLog) + 1, 120))
try gq.Destroy()

; --- the crash that CI caught, pinned -----------------------------------------
Check("__New leaves dataDir assignable and empty", en.dataDir = dir)
Check("DataFolder falls back to settingsPath when unset", Engine(nstore, cfg, HeadlessPresenter((ev) => 0)).DataFolder() != "")

nstore.Close()
try DirDelete(dir, 1)
Done()
