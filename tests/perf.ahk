#Requires AutoHotkey v2.0
#SingleInstance Force
OnError((e, m) => (FileAppend("CRASH " e.Message " line " e.Line "`n", A_ScriptDir "\perf-results.txt", "UTF-8"), ExitApp(3)))
#Include ..\src\Json.ahk
#Include ..\src\Matcher.ahk
#Include ..\src\Ranker.ahk
#Include ..\src\Sqlite.ahk
#Include ..\src\Store.ahk
; Speed check on N synthetic notes. Writes measured numbers to tests\perf-results.txt.
; Fails only on a generous regression bound (keystroke match < 100 ms); the numbers themselves are the result.

TP(m) => FileAppend(Round(A_TickCount - T00) " ms: " m "`n", A_ScriptDir "\perf-progress.txt", "UTF-8")
T00 := A_TickCount
N := A_Args.Length ? Integer(A_Args[1]) : 10000
words := StrSplit("deploy server invoice customer meeting report budget alpha beta gamma delta release branch commit review ticket email signature address phone number account password reset token build test staging production database backup restore monitor alert queue worker cache index search filter", " ")
dir := A_Temp "\pp-perf-" A_TickCount
DirCreate(dir)
out := "N=" N "`n"
failed := 0

; build notes.json (this is the import workload)
Random(1, 1)
TP("start")
parts := []
loop N {
    t := ""
    loop 14
        t .= words[Random(1, words.Length)] " "
    parts.Push('{"id":"p' A_Index '","title":"' words[Random(1, words.Length)] " " A_Index '","text":"' Trim(t) '","tags":["' words[Random(1, words.Length)] '","' words[Random(1, words.Length)] '"]}')
}
txt := '{"notes":['
for i, p in parts
    txt .= (i > 1 ? "," : "") p
txt .= "]}"
TP("json text built")
FileAppend(txt, dir "\notes.json", "UTF-8")
TP("notes.json written")

DLL := A_ScriptDir "\..\lib\sqlite3.dll"
TP("before open")
s := Store(dir, DLL)
t0 := QPC()
s.Open()
TP("opened")
tMig := QPC() - t0
out .= "open+migrate (" N " notes): " Round(tMig, 1) " ms`n"
if s.count != N {
    out .= "FAIL count " s.count "`n", failed++
}
s.Close()
s := Store(dir, DLL)
t0 := QPC()
s.Open()
out .= "reopen existing db: " Round(QPC() - t0, 1) " ms`n"

ctx := Map("exe", "notepad.exe", "title", "Untitled")
worst := 0
for q in ["de", "dep", "depl", "deploy", "deploy ser", "invoice cust", "zzzzqq", "p5000", "ed"] {
    best := 1e9, sum := 0, reps := 20, rc := 0
    loop reps {
        t0 := QPC()
        r := Ranker.Rank(s, q, ctx, 5)
        d := QPC() - t0
        sum += d, best := Min(best, d), rc := r.Length
    }
    avg := sum / reps
    worst := Max(worst, avg)
    out .= Format("match '{1}': avg {2} ms, best {3} ms, {4} results`n", q, Round(avg, 1), Round(best, 1), rc)
}
if worst > 100 {
    out .= "FAIL worst keystroke match " Round(worst, 1) " ms > 100`n", failed++
}

; CRUD round trip
sa := 0, su := 0, sd := 0, reps := 100
loop reps {
    t0 := QPC()
    id := s.Add(Map("title", "perf", "text", "perf note body " A_Index, "tags", ["perf"]))
    sa += QPC() - t0
    t0 := QPC()
    s.Update(id, Map("text", "perf note changed " A_Index))
    su += QPC() - t0
    t0 := QPC()
    s.Delete(id)
    sd += QPC() - t0
}
out .= Format("CRUD avg over {1}: add {2} ms, update {3} ms, delete {4} ms`n", reps, Round(sa / reps, 1), Round(su / reps, 1), Round(sd / reps, 1))
t0 := QPC()
s.Record("p1")
out .= "record use: " Round(QPC() - t0, 1) " ms`n"
s.Close()
out .= "failed=" failed "`n"
FileAppend(out, A_ScriptDir "\perf-results.txt", "UTF-8")
try DirDelete(dir, 1)
ExitApp(failed)

QPC() {
    static f := 0
    if !f {
        DllCall("QueryPerformanceFrequency", "Int64*", &fr := 0)
        f := fr
    }
    DllCall("QueryPerformanceCounter", "Int64*", &c := 0)
    return c * 1000 / f
}
