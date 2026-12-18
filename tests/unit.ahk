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
#Include ..\src\Engine.ahk
#Include ..\src\AiGhost.ahk
#Include ..\src\Model.ahk
#Include ..\src\Actions.ahk
#Include ..\src\Secret.ahk
#Include _harness.ahk
; Unit tests for the pure logic. Writes results to tests\unit-results.txt, exit code = failures.

Harness(A_ScriptDir "\unit-results.txt")

; --- JSON
d := Json.Parse('{"a":[1,2.5,"x\n\u00e9"],"b":{"c":true,"d":null}}')
Check("json parse array", d["a"].Length = 3 && d["a"][2] = 2.5)
Check("json escapes", d["a"][3] = "x`n" Chr(0xE9))
Check("json bool/null", d["b"]["c"] = 1 && d["b"]["d"] = "")
Check("json roundtrip", Json.Parse(Json.Stringify(d))["a"][3] = "x`n" Chr(0xE9))
Check("json rejects trailing", Throws(() => Json.Parse('{"a":1} x')))
Check("json rejects bad", Throws(() => Json.Parse('{"a":}')))
Check("json BOM ok", Json.Parse(Chr(0xFEFF) '[1]')[1] = 1)

Check("compact json", Json.Stringify(Map("a", [1, "b"]), "", "") = '{"a":[1,"b"]}')

; --- store (SQLite)
DLL := A_ScriptDir "\..\lib\sqlite3.dll"
dir := A_Temp "\pp-unit-" A_TickCount
s := Store(dir, DLL)
migrated := s.Open()
Check("fresh db seeds 3 notes", !migrated && s.count = 3 && FileExist(dir "\notes.db"))
Check("db is WAL", s.db.Query("PRAGMA journal_mode;")[1][1] = "wal")
Check("schema version 1", s.db.Query("PRAGMA user_version;")[1][1] = "1")
s.Close()

; migration from notes.json + usage.json
dirM := A_Temp "\pp-unit-mig-" A_TickCount
DirCreate(dirM)
FileAppend('{"notes":[{"id":"a","title":"Deploy cmd","text":"npm run deploy -- --prod","tags":["dev","shell"]},' .
    '{"id":"b","text":"Thanks for your email, I will reply soon.","tags":["email"]},' .
    '{"id":"c","title":"Staging URL","text":"https://staging.example.com","tags":["link"],"apps":["chrome.exe"]},' .
    '{"id":"d","title":"Ünïcode","text":"Grüße aus Köln","tags":["de"]}]}', dirM "\notes.json", "UTF-8")
FileAppend('{"b":{"uses":7,"last":"20260101000000"}}', dirM "\usage.json", "UTF-8")
s := Store(dirM, DLL)
Check("migration reports true", s.Open() = true)
Check("migrated 4 notes", s.count = 4)
Check("notes.json renamed, not deleted", !FileExist(dirM "\notes.json") && FileExist(dirM "\notes.json.migrated"))
Check("usage.json renamed, not deleted", !FileExist(dirM "\usage.json") && FileExist(dirM "\usage.json.migrated"))
Check("usage carried over", s.Find("b")["uses"] = 7)
Check("unicode round trip", s.Find("d")["text"] = "Gr" Chr(0xFC) Chr(0xDF) "e aus K" Chr(0xF6) "ln")
s.Close()
s := Store(dirM, DLL)
Check("reopen does not re-migrate", s.Open() = false && s.count = 4)

ctx := Map("exe", "notepad.exe", "title", "Untitled")
chrome := Map("exe", "chrome.exe", "title", "Google")

r := Ranker.Rank(s, "DEPLOY", ctx)
Check("case-insensitive", r.Length = 1 && r[1]["id"] = "a")
r := Ranker.Rank(s, "reply soon", ctx)
Check("multi-word anywhere in text", r.Length = 1 && r[1]["id"] = "b")
r := Ranker.Rank(s, "prod", ctx)
Check("match inside a word", r.Length = 1 && r[1]["id"] = "a")
r := Ranker.Rank(s, "shell", ctx)
Check("match on tag", r.Length = 1 && r[1]["id"] = "a")
r := Ranker.Rank(s, "staging", ctx)
Check("app-only note hidden elsewhere", r.Length = 0)
r := Ranker.Rank(s, "staging", chrome)
Check("app-only note shown in its app", r.Length = 1 && r[1]["id"] = "c")
r := Ranker.Rank(s, "k" Chr(0xF6) "ln", ctx)
Check("unicode match", r.Length = 1 && r[1]["id"] = "d")
r := Ranker.Rank(s, "zzzz", ctx)
Check("no match is empty", r.Length = 0)
r := Ranker.Rank(s, "e", ctx, 2)
Check("limit respected (1-char token via LIKE)", r.Length <= 2 && r.Length >= 1)
r := Ranker.Rank(s, "de", ctx)
Check("2-char token works (LIKE path)", r.Length >= 1)
Check("regex/SQL chars are literal", Ranker.Rank(s, "a.c(", ctx).Length = 0 && Ranker.Rank(s, "100%", ctx).Length = 0 && Ranker.Rank(s, "x'y", ctx).Length = 0)
Check("FTS quote in query is safe", Ranker.Rank(s, 'a"b c', ctx).Length = 0)
Check("note with b ranks by usage on empty query", Ranker.Rank(s, "", ctx)[1]["id"] = "b")

; --- CRUD, FTS stays in sync
id := s.Add(Map("title", "Zebra crossing", "text", "unique-needle-text", "tags", ["animal"]))
Check("add returns id", id != "" && s.count = 5)
Check("added note searchable", Ranker.Rank(s, "needle", ctx).Length = 1)
s.Update(id, Map("text", "other-haystack"))
Check("update re-indexes (old text gone)", Ranker.Rank(s, "needle", ctx).Length = 0)
Check("update re-indexes (new text found)", Ranker.Rank(s, "haystack", ctx).Length = 1)
s.Delete(id)
Check("delete removes from search", Ranker.Rank(s, "haystack", ctx).Length = 0 && s.count = 4)
Check("empty text rejected", Throws(() => s.Add(Map("text", "  "))))
Check("duplicate id rejected", Throws(() => s.Add(Map("id", "a", "text", "x"))))
Check("update unknown id rejected", Throws(() => s.Update("nope", Map("text", "x"))))
Check("delete unknown id rejected", Throws(() => s.Delete("nope")))

; --- ranking by use
s.Record("c"), s.Record("c"), s.Record("c")
r := Ranker.Rank(s, "e", chrome, 5)
Check("used note ranks above unused for same match", r.Length >= 2 && r[1]["id"] = "c")
s.Close()
s := Store(dirM, DLL)
s.Open()
Check("usage persists across reopen", s.Find("c")["uses"] = 3)
s.Close()

; --- bad notes.json: nothing renamed, nothing imported
dirB := A_Temp "\pp-unit-bad-" A_TickCount
DirCreate(dirB)
FileAppend('{"notes":[{"id":"x","text":""}]}', dirB "\notes.json", "UTF-8")
sb := Store(dirB, DLL)
Check("bad notes.json is rejected", Throws(() => sb.Open()))
Check("bad notes.json left in place", FileExist(dirB "\notes.json") && !FileExist(dirB "\notes.json.migrated"))
sb.Close()
dirD := A_Temp "\pp-unit-dup-" A_TickCount
DirCreate(dirD)
FileAppend('{"notes":[{"id":"x","text":"a"},{"id":"x","text":"b"}]}', dirD "\notes.json", "UTF-8")
sd := Store(dirD, DLL)
Check("duplicate ids in notes.json rejected", Throws(() => sd.Open()))
sd.Close()

; --- settings
cfg := Settings.Load(dir "\settings.json")
Check("settings defaults written", cfg["maxResults"] = 5 && FileExist(dir "\settings.json"))
Check("focusMode default is popup", cfg["focusMode"] = "popup")
FileDelete(dir "\settings.json")
FileAppend('{"focusMode":"ghost"}', dir "\settings.json", "UTF-8")
Check("focusMode ghost kept", Settings.Load(dir "\settings.json")["focusMode"] = "ghost")
FileDelete(dir "\settings.json")
FileAppend('{"focusMode":"nonsense"}', dir "\settings.json", "UTF-8")
Check("unknown focusMode coerced to off", Settings.Load(dir "\settings.json")["focusMode"] = "off")
FileDelete(dir "\settings.json")
FileAppend('{"maxResults":99,"minChars":"x","theme":"dark"}', dir "\settings.json", "UTF-8")
cfg := Settings.Load(dir "\settings.json")
Check("settings clamp and fallback", cfg["maxResults"] = 10 && cfg["minChars"] = 2 && cfg["theme"] = "dark")

FileDelete(dir "\settings.json")
FileAppend('{"maxResults": 3,, broken', dir "\settings.json", "UTF-8")
cfg := Settings.Load(dir "\settings.json")
Check("broken settings.json falls back to defaults", cfg["maxResults"] = 5 && Settings.loadError != "" && FileExist(dir "\settings.json"))

; --- focus classification (typing bar / search bar detection)
Check("win32 plain Edit is editable", Focus.ClassifyWin32("Edit", 0) = "edit")
Check("win32 RichEdit family is editable", Focus.ClassifyWin32("RichEditD2DPT", 0) = "edit" && Focus.ClassifyWin32("RICHEDIT50W", 0) = "edit")
Check("win32 password style wins", Focus.ClassifyWin32("Edit", 0x20) = "password" && Focus.ClassifyWin32("Edit", 0x820) = "password")
Check("win32 read-only style", Focus.ClassifyWin32("Edit", 0x800) = "readonly")
Check("win32 unknown class is not editable", Focus.ClassifyWin32("Chrome_RenderWidgetHostHWND", 0) = "" && Focus.ClassifyWin32("Button", 0) = "")

; --- which interpreter runs the MSAA probe ------------------------------------------
; A compiled build can report the app's own exe as A_AhkPath; launching that would start a second
; Clavo instead of a probe and silently cost focus detection on every real machine.
ahkReal := A_AhkPath
Check("the interpreter running this test is accepted", Focus.PickInterpreter([ahkReal], "")["ok"] = 1)
Check("the app itself is never accepted as the probe interpreter",
    Focus.PickInterpreter([ahkReal], ahkReal)["ok"] = 0)
Check("a file that is not named like an interpreter is refused",
    Focus.PickInterpreter([A_ScriptDir "\..\PromptPocket.ahk"], "")["ok"] = 0)
Check("a missing interpreter is refused",
    Focus.PickInterpreter([A_ScriptDir "\nope\AutoHotkey64.exe"], "")["ok"] = 0)
Check("an empty candidate is skipped, the next one wins",
    Focus.PickInterpreter(["", ahkReal], "")["ok"] = 1 && Focus.PickInterpreter(["", ahkReal], "")["exe"] = ahkReal)
Check("nothing acceptable says why", InStr(Focus.PickInterpreter([], "")["why"], "interpreter") > 0)
Check("the picker never returns the app even when it is listed first",
    Focus.PickInterpreter([ahkReal, A_ScriptDir "\..\PromptPocket.ahk"], "")["exe"] = ahkReal)
Check("msaa text role is editable", Focus.ClassifyMsaa(42, 0) = "edit")
Check("msaa protected is password", Focus.ClassifyMsaa(42, 0x20000000) = "password")
Check("msaa read-only", Focus.ClassifyMsaa(42, 0x40) = "readonly")
Check("msaa unavailable is nothing", Focus.ClassifyMsaa(42, 0x1) = "")
Check("msaa non-text role is nothing", Focus.ClassifyMsaa(43, 0) = "")

; --- engine note commands (headless manager contract) and candidate cut
dirE := A_Temp "\pp-unit-eng-" A_TickCount
DirCreate(dirE)
se := Store(dirE, DLL)
se.Open()
ecfg := Settings.Defaults()
ecfg["logFile"] := dirE "\events.log"
fake := {Render: (*) => 0, Hide: (*) => 0}
en := Engine(se, ecfg, fake)

; --- engine ghost text
en.items := [Map("id", "deploy", "title", "Deploy command", "text", "npm run deploy -- --prod", "tags", [], "apps", [], "score", 1)]
en.sel := 1
Check("ghost completes the typed prefix", en.GhostText("np") = "m run deploy -- --prod")
Check("ghost is the full note without a prefix", en.GhostText("zzz") = "npm run deploy -- --prod" && en.GhostText("") = "npm run deploy -- --prod")
Check("ghost is empty once fully typed", en.GhostText("npm run deploy -- --prod") = "")
en.items := []
Check("ghost is empty with no items", en.GhostText("np") = "")
en.Command('{"cmd":"add-note","id":"t1","title":"Zebra","body":"stripes forever","tags":["animal"]}')
en.Command('{"cmd":"add-note","id":"t1","body":"dup"}')
en.Command('{"cmd":"update-note","id":"t1","body":"stripes and more"}')
en.Command('{"cmd":"update-note","id":"nope","body":"x"}')
en.Command('{"cmd":"list-notes"}')
en.Command('{"cmd":"delete-note","id":"t1"}')
en.Command('{"cmd":"delete-note","id":"t1"}')
ev := FileRead(dirE "\events.log", "UTF-8")
Check("add-note acked ok", InStr(ev, '"event":"note-ack","id":"t1","ok":1,"op":"add"'))
Check("duplicate add-note acked with error", RegExMatch(ev, '"error":"duplicate note id[^}]*"event":"note-ack","id":"t1","ok":0,"op":"add"'))
Check("update-note acked ok", InStr(ev, '"event":"note-ack","id":"t1","ok":1,"op":"update"'))
Check("unknown update-note acked with error", RegExMatch(ev, '"error":"unknown note id[^}]*"id":"nope","ok":0,"op":"update"'))
Check("list-notes emits notes event with the note", InStr(ev, '"event":"notes"') && InStr(ev, '"stripes and more"'))
Check("delete-note ok then error on repeat", InStr(ev, '"id":"t1","ok":1,"op":"delete"') && InStr(ev, '"id":"t1","ok":0,"op":"delete"'))
en.Command('{"cmd":"add-note","id":"x1","title":"Ex","body":"exported body","tags":["t"]}')
expPath := dirE "\\export.json"
en.Command('{"cmd":"export-notes","path":' Json.Stringify(expPath, "", "") '}')
Check("export writes a notes file", FileExist(expPath) && Json.Parse(FileRead(expPath, "UTF-8"))["notes"].Length >= 1)
en.Command('{"cmd":"delete-note","id":"x1"}')
en.Command('{"cmd":"import-notes","path":' Json.Stringify(expPath, "", "") '}')
Check("import restores the note", se.Find("x1") != "")
en.Command('{"cmd":"import-notes","path":' Json.Stringify(expPath, "", "") '}')
ev := FileRead(dirE "\\events.log", "UTF-8")
Check("import skips existing ids", InStr(ev, '"added":0') && RegExMatch(ev, '"skipped":[1-9]'))
en.Command('{"cmd":"import-notes","path":' Json.Stringify(dirE "\\missing.json", "", "") '}')
ev := FileRead(dirE "\\events.log", "UTF-8")
Check("import of a missing file acked with error", InStr(ev, '"event":"file-ack"') && InStr(ev, '"ok":0,"op":"import"'))
en.settingsPath := dirE "\\settings.json"
FileAppend('{"minChars":4,"excludeApps":["foo.exe"],"triggerMode":"prefix"}', en.settingsPath, "UTF-8")
en.Command('{"cmd":"reload-settings"}')
Check("reload-settings applies runtime keys", ecfg["minChars"] = 4 && ecfg["triggerMode"] = "prefix" && ecfg["excludeApps"][1] = "foo.exe")
FileDelete(en.settingsPath)
FileAppend('{oops', en.settingsPath, "UTF-8")
en.Command('{"cmd":"reload-settings"}')
Check("broken settings on reload keeps current values", ecfg["minChars"] = 4)
se.Close()

dirU := A_Temp "\pp-unit-cut-" A_TickCount
DirCreate(dirU)
su := Store(dirU, DLL)
su.Open()
loop 30
    su.Add(Map("id", "c" A_Index, "text", "common phrase " A_Index))
su.Record("c30"), su.Record("c30")
cand := su.Candidates(["common"], 5)
hit := false
for n in cand
    if n["id"] = "c30"
        hit := true
Check("candidate cut keeps the most used note", cand.Length = 5 && hit)
su.Close()
try DirDelete(dirE, 1)
try DirDelete(dirU, 1)

; --- AI ghost settings and pure logic
FileDelete(dir "\settings.json")
FileAppend('{"ghostSource":"ai","aiMaxWords":99,"aiDebounceMs":5}', dir "\settings.json", "UTF-8")
cfg := Settings.Load(dir "\settings.json")
Check("ghostSource ai kept", cfg["ghostSource"] = "ai")
Check("ai limits clamped", cfg["aiMaxWords"] = 40 && cfg["aiDebounceMs"] = 100)
FileDelete(dir "\settings.json")
FileAppend('{"ghostSource":"cloud"}', dir "\settings.json", "UTF-8")
Check("unknown ghostSource coerced to notes", Settings.Load(dir "\settings.json")["ghostSource"] = "notes")
FileDelete(dir "\settings.json")
Check("ghostSource default notes", Settings.Load(dir "\settings.json")["ghostSource"] = "notes")

p := AiGhost.BuildPrompt("post about pricing", "The meeting has been moved to", 15)
q := AiGhost.BuildPrompt("", "hi there", 15)
Check("ai prompt carries typed text", InStr(p, "Text so far: The meeting has been moved to"))
Check("ai prompt carries context", InStr(p, "Context: post about pricing"))
Check("ai prompt caps words", InStr(p, "At most 15 words"))
Check("ai prompt is ChatML", SubStr(p, 1, 18) = "<|im_start|>system")
Check("ai prompt ends in the assistant turn", SubStr(p, -22) = "<|im_start|>assistant`n")
; The worked examples carry a "Context:" line of their own and the system line mentions the
; word, so assert the live turn directly instead of counting occurrences.
Check("ai prompt without context: no live context line", !InStr(q, "Context: hi there"))
Check("ai prompt ends with the live turn", InStr(q, "Text so far: hi there<|im_end|>`n<|im_start|>assistant`n"))

Check("ai clean strips quotes", AiGhost.CleanCompletion("'quoted text'", 15) = "quoted text" || AiGhost.CleanCompletion('"quoted text"', 15) = "quoted text")
Check("ai clean flattens newline", AiGhost.CleanCompletion("line one`nline two", 15) = "line one line two")
Check("ai clean caps words", AiGhost.CleanCompletion("one two three four five", 3) = "one two three")
Check("ai clean empty on whitespace", AiGhost.CleanCompletion("  `t ", 15) = "")
Check("ai join adds a space", AiGhost.JoinTyped("moved to", "next Friday") = " next Friday")
Check("ai join keeps existing space", AiGhost.JoinTyped("moved to ", "next Friday") = "next Friday")
Check("ai join no space before punctuation", AiGhost.JoinTyped("moved to", ", next Friday") = ", next Friday")

; --- the caret a control reports when the OS caret rectangle misses it --------------------
; The follow reads the thread's caret rectangle, which does not move for every caret move. The
; control itself is asked in that case, so the measurement is tested on its own here: a plain Edit
; whose caret is moved programmatically, including to end-of-text where EM_POSFROMCHAR answers -1.
gu := Gui("+AlwaysOnTop", "clavo-caret-unit")
gu.AddEdit("w420 h100 Multi", "first line`nsecond line")
gu.Show("w440 h130")
WinActivate("clavo-caret-unit")
Sleep(400)
gu["Edit1"].Focus()
Sleep(400)
eh := gu["Edit1"].Hwnd
Check("EM_GETSEL is read for a plain Edit", Win.CaretSel(eh) != "")
Check("a control that is not an Edit is not measured", Win.CaretSel(gu.Hwnd) = "")
SendMessage(0x00B1, 0, 0, eh)                 ; EM_SETSEL 0,0: the caret at the start
Sleep(150)
p0 := Win.ControlCaretPos(eh, 0, 13)
Check("the caret at the start of the text is measured", IsObject(p0) && p0["x"] > 0 && p0["y"] > 0,
    IsObject(p0) ? p0["x"] "," p0["y"] : "not measured")
elen := SendMessage(0x000E, 0, 0, eh)          ; WM_GETTEXTLENGTH
SendMessage(0x00B1, elen, elen, eh)            ; EM_SETSEL at end-of-text
Sleep(150)
pEnd := Win.ControlCaretPos(eh, elen, 13)
Check("the end-of-text caret is measured, not the -1 EM_POSFROMCHAR answer",
    IsObject(pEnd) && pEnd["x"] > 0 && pEnd["y"] > 0 && pEnd["x"] != 65535 && pEnd["y"] != 65535,
    IsObject(pEnd) ? pEnd["x"] "," pEnd["y"] : "not measured")
Check("the end-of-text caret is to the right of the start", IsObject(p0) && IsObject(pEnd) && pEnd["x"] > p0["x"],
    IsObject(p0) && IsObject(pEnd) ? p0["x"] " -> " pEnd["x"] : "")
try gu.Destroy()

try DirDelete(dir, 1)
try DirDelete(dirM, 1)
try DirDelete(dirB, 1)
try DirDelete(dirD, 1)
Done()
