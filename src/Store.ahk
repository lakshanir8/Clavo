#Requires AutoHotkey v2.0
; Notes store on SQLite (WAL, FTS5 trigram index). The engine is the only process that opens notes.db.
; First start: notes.json / usage.json are imported, then renamed *.migrated (nothing is deleted).
;
; Note shape (Map): id, title, text, tags[], apps[], uses, last (yyyyMMddHHmmss or "")

TP2(m) {
    if EnvGet("PP_TRACE") != ""
        FileAppend(A_TickCount " " m "`n", EnvGet("PP_TRACE"), "UTF-8")
}

class Store {
    static SCHEMA_VERSION := 1

    __New(dir, dllPath := "") {
        this.dir := dir
        this.dbPath := dir "\notes.db"
        this.dllPath := dllPath != "" ? dllPath : A_ScriptDir "\lib\sqlite3.dll"
        this.db := ""
        this.count := 0
    }

    ; compatibility with the earlier JSON store API
    Load() => this.Open()

    Open() {
        DirCreate(this.dir)
        if Sqlite.dllPath = ""
            Sqlite.Init(this.dllPath)
        fresh := !FileExist(this.dbPath)
        this.db := Sqlite(this.dbPath)
        this.db.Exec("PRAGMA busy_timeout=3000;")
        this.db.Query("PRAGMA journal_mode=WAL;")
        this.db.Exec("PRAGMA synchronous=NORMAL;")
        ver := Integer(this.db.Query("PRAGMA user_version;")[1][1])
        if ver > Store.SCHEMA_VERSION
            throw Error("notes.db was created by a newer Clavo (schema " ver ")")
        if ver < 1
            this.CreateSchema()
        migrated := false
        if FileExist(this.dir "\notes.json") {
            this.ImportJson(this.dir "\notes.json")
            migrated := true
        } else if fresh
            this.Seed()
        this.RefreshCount()
        return migrated
    }

    Close() {
        if IsObject(this.db)
            this.db.Close()
        this.db := ""
    }

    CreateSchema() {
        this.db.Exec("
        (
        CREATE TABLE IF NOT EXISTS notes(
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL DEFAULT '',
            body TEXT NOT NULL,
            tags TEXT NOT NULL DEFAULT '[]',
            apps TEXT NOT NULL DEFAULT '[]',
            use_count INTEGER NOT NULL DEFAULT 0,
            last_used TEXT NOT NULL DEFAULT '',
            created TEXT NOT NULL DEFAULT '',
            updated TEXT NOT NULL DEFAULT '');
        CREATE VIRTUAL TABLE IF NOT EXISTS notes_fts USING fts5(title, body, tags, content='notes', content_rowid='rowid', tokenize='trigram');
        CREATE TRIGGER IF NOT EXISTS notes_ai AFTER INSERT ON notes BEGIN
            INSERT INTO notes_fts(rowid, title, body, tags) VALUES (new.rowid, new.title, new.body, new.tags);
        END;
        CREATE TRIGGER IF NOT EXISTS notes_ad AFTER DELETE ON notes BEGIN
            INSERT INTO notes_fts(notes_fts, rowid, title, body, tags) VALUES ('delete', old.rowid, old.title, old.body, old.tags);
        END;
        CREATE TRIGGER IF NOT EXISTS notes_au AFTER UPDATE OF title, body, tags ON notes BEGIN
            INSERT INTO notes_fts(notes_fts, rowid, title, body, tags) VALUES ('delete', old.rowid, old.title, old.body, old.tags);
            INSERT INTO notes_fts(rowid, title, body, tags) VALUES (new.rowid, new.title, new.body, new.tags);
        END;
        PRAGMA user_version=1;
        )")
    }

    RefreshCount() {
        this.count := Integer(this.db.Query("SELECT count(*) FROM notes")[1][1])
    }

    Seed() {
        this.Add(Map("id", "welcome", "title", "Welcome", "text", "Add your own snippets from the manager.", "tags", ["help"]))
        this.Add(Map("id", "sig", "title", "Email signature", "text", "Best regards,`nLakshan", "tags", ["email", "signature"]))
        this.Add(Map("id", "gh", "title", "GitHub profile", "text", "https://github.com/", "tags", ["link", "github"], "apps", ["chrome.exe", "msedge.exe", "firefox.exe"]))
    }

    ; ---- validation ---------------------------------------------------
    static StrList(v) {
        out := []
        if v is Array
            for x in v
                if Trim(String(x)) != ""
                    out.Push(Trim(String(x)))
        return out
    }

    static Body(m) => m.Has("text") ? String(m["text"]) : (m.Has("body") ? String(m["body"]) : "")

    static NewId() {
        static n := 0
        n++
        return "n" A_NowUTC Format("{:03X}", Random(0, 4095)) n
    }

    ; ---- CRUD ---------------------------------------------------------
    ; Add(note) -> id. Throws on invalid input.
    Add(m) {
        body := Store.Body(m)
        if Trim(body) = ""
            throw Error("note has no text")
        id := m.Has("id") && Trim(String(m["id"])) != "" ? String(m["id"]) : Store.NewId()
        if this.Find(id) != ""
            throw Error("duplicate note id '" id "'")
        this.db.Exec("INSERT INTO notes(id,title,body,tags,apps,created,updated) VALUES(?,?,?,?,?,?,?)",
            [id, m.Has("title") ? String(m["title"]) : "", body,
             Json.Stringify(Store.StrList(m.Has("tags") ? m["tags"] : []), "", ""),
             Json.Stringify(Store.StrList(m.Has("apps") ? m["apps"] : []), "", ""), A_Now, A_Now])
        this.count += 1
        return id
    }

    Update(id, m) {
        n := this.Find(id)
        if n = ""
            throw Error("unknown note id '" id "'")
        title := m.Has("title") ? String(m["title"]) : n["title"]
        body := (m.Has("text") || m.Has("body")) ? Store.Body(m) : n["text"]
        if Trim(body) = ""
            throw Error("note has no text")
        tags := m.Has("tags") ? Store.StrList(m["tags"]) : n["tags"]
        apps := m.Has("apps") ? Store.StrList(m["apps"]) : n["apps"]
        this.db.Exec("UPDATE notes SET title=?, body=?, tags=?, apps=?, updated=? WHERE id=?",
            [title, body, Json.Stringify(tags, "", ""), Json.Stringify(apps, "", ""), A_Now, id])
    }

    Delete(id) {
        if this.db.Exec("DELETE FROM notes WHERE id=?", [id]) < 1
            throw Error("unknown note id '" id "'")
        this.count -= 1
    }

    static Row(r) {
        return Map("id", r[1], "title", r[2], "text", r[3],
            "tags", r[4] = "" ? [] : Json.Parse(r[4]), "apps", r[5] = "" ? [] : Json.Parse(r[5]),
            "uses", Integer(r[6]), "last", r[7])
    }
    static COLS => "id,title,body,tags,apps,use_count,last_used"

    Find(id) {
        r := this.db.Query("SELECT " Store.COLS " FROM notes WHERE id=?", [id])
        return r.Length ? Store.Row(r[1]) : ""
    }

    All() {
        out := []
        for r in this.db.Query("SELECT " Store.COLS " FROM notes ORDER BY title COLLATE NOCASE, id")
            out.Push(Store.Row(r))
        return out
    }

    Record(id) {
        this.db.Exec("UPDATE notes SET use_count = use_count + 1, last_used=? WHERE id=?", [A_Now, id])
    }

    ; ---- search -------------------------------------------------------
    ; Candidate notes for the tokens (all tokens must occur). Scoring happens in Matcher/Ranker.
    ; When more than `limit` notes match, the most used and most recent ones are kept.
    Candidates(tokens, limit := 500) {
        out := []
        if tokens.Length = 0 {
            for r in this.db.Query("SELECT " Store.COLS " FROM notes ORDER BY use_count DESC, last_used DESC, rowid LIMIT ?", [limit])
                out.Push(Store.Row(r))
            return out
        }
        useFts := true
        for t in tokens
            if StrLen(t) < 3
                useFts := false
        if useFts {
            q := ""
            for t in tokens
                q .= (q = "" ? "" : " AND ") '"' StrReplace(t, '"', '""') '"'
            rows := this.db.Query("SELECT " Store.ColsN() " FROM notes_fts f JOIN notes n ON n.rowid=f.rowid WHERE notes_fts MATCH ? ORDER BY n.use_count DESC, n.last_used DESC, n.rowid LIMIT ?", [q, limit])
        } else {
            sql := "SELECT " Store.COLS " FROM notes WHERE "
            params := []
            for i, t in tokens {
                sql .= (i > 1 ? " AND " : "") "(title LIKE ? ESCAPE '\' OR body LIKE ? ESCAPE '\' OR tags LIKE ? ESCAPE '\')"
                like := "%" StrReplace(StrReplace(StrReplace(t, "\", "\\"), "%", "\%"), "_", "\_") "%"
                params.Push(like, like, like)
            }
            params.Push(limit)
            rows := this.db.Query(sql " ORDER BY use_count DESC, last_used DESC, rowid LIMIT ?", params)
        }
        for r in rows
            out.Push(Store.Row(r))
        return out
    }

    static ColsN() => "n.id,n.title,n.body,n.tags,n.apps,n.use_count,n.last_used"

    ; ---- migration ----------------------------------------------------
    ImportJson(path) {
        TP2("import: read")
        doc := Json.Parse(FileRead(path, "UTF-8"))
        TP2("import: parsed")
        if !(doc is Map) || !doc.Has("notes") || !(doc["notes"] is Array)
            throw Error('notes.json needs {"notes":[...]}')
        seen := Map()
        for i, raw in doc["notes"] {          ; validate everything before touching the DB
            if !(raw is Map) || Trim(Store.Body(raw)) = ""
                throw Error("note #" i " in notes.json has no text")
            id := raw.Has("id") ? String(raw["id"]) : "n" i
            if seen.Has(id)
                throw Error("duplicate note id '" id "' in notes.json")
            seen[id] := 1
        }
        TP2("import: validated")
        this.db.Begin()
        try {
            for i, raw in doc["notes"] {
                id := raw.Has("id") ? String(raw["id"]) : "n" i
                if this.Find(id) = ""
                    this.Add(Map("id", id, "title", raw.Has("title") ? raw["title"] : "", "text", Store.Body(raw),
                        "tags", raw.Has("tags") ? raw["tags"] : [], "apps", raw.Has("apps") ? raw["apps"] : []))
            }
            upath := this.dir "\usage.json"
            if FileExist(upath) {
                try {
                    u := Json.Parse(FileRead(upath, "UTF-8"))
                    for id, v in u
                        if v is Map && v.Has("uses") && v.Has("last")
                            this.db.Exec("UPDATE notes SET use_count=?, last_used=? WHERE id=?", [Integer(v["uses"]), String(v["last"]), id])
                }
            }
            this.db.Commit()
        } catch as e {
            this.db.Rollback()
            throw e
        }
        Store.MoveAside(path)
        if FileExist(this.dir "\usage.json")
            Store.MoveAside(this.dir "\usage.json")
    }

    ; ---- manager import / export (files chosen by the user; nothing is renamed or deleted) ----
    Export(path) {
        out := []
        for n in this.All()
            out.Push(Map("id", n["id"], "title", n["title"], "text", n["text"], "tags", n["tags"], "apps", n["apps"]))
        FileOpen(path, "w", "UTF-8").Write(Json.Stringify(Map("notes", out)) "`n")
        return out.Length
    }

    ; Adds notes from a {"notes":[...]} file. Existing ids are skipped, never overwritten.
    ; All-or-nothing: an invalid note aborts the import. Returns Map("added", n, "skipped", n).
    Import(path) {
        doc := Json.Parse(FileRead(path, "UTF-8"))
        if !(doc is Map) || !doc.Has("notes") || !(doc["notes"] is Array)
            throw Error('file needs {"notes":[...]}')
        for i, raw in doc["notes"]
            if !(raw is Map) || Trim(Store.Body(raw)) = ""
                throw Error("note #" i " has no text")
        added := 0, skipped := 0
        this.db.Begin()
        try {
            for raw in doc["notes"] {
                if raw.Has("id") && Trim(String(raw["id"])) != "" && this.Find(String(raw["id"])) != "" {
                    skipped++
                    continue
                }
                this.Add(raw)
                added++
            }
            this.db.Commit()
        } catch as e {
            this.db.Rollback()
            this.RefreshCount()
            throw e
        }
        return Map("added", added, "skipped", skipped)
    }

    static MoveAside(path) {
        dest := path ".migrated"
        if FileExist(dest)
            dest := path "." A_Now ".migrated"
        FileMove(path, dest)
    }
}
