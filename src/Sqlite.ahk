#Requires AutoHotkey v2.0
; Thin SQLite layer over sqlite3.dll using DllCall (UTF-16 API). No third-party wrapper.

class Sqlite {
    static dllPath := ""

    static Init(path) {
        if !FileExist(path)
            throw Error("sqlite3.dll not found at " path)
        if !DllCall("LoadLibrary", "Str", path, "Ptr")
            throw Error("could not load sqlite3.dll")
        Sqlite.dllPath := path
    }

    static Fn(name) => Sqlite.dllPath "\" name

    __New(file) {
        this.db := 0
        rc := DllCall(Sqlite.Fn("sqlite3_open16"), "Str", file, "Ptr*", &db := 0, "Int")
        this.db := db
        if rc != 0
            throw Error("sqlite open failed (" rc "): " this.Err())
    }

    Err() => this.db ? StrGet(DllCall(Sqlite.Fn("sqlite3_errmsg16"), "Ptr", this.db, "Ptr"), "UTF-16") : "no db"

    Close() {
        if this.db {
            DllCall(Sqlite.Fn("sqlite3_close"), "Ptr", this.db)
            this.db := 0
        }
    }

    ; Run one statement (or several separated by ';' when no params) and return changes().
    Exec(sql, params := []) {
        if params.Length = 0 && InStr(sql, ";") {
            rc := DllCall(Sqlite.Fn("sqlite3_exec"), "Ptr", this.db, "AStr", sql, "Ptr", 0, "Ptr", 0, "Ptr", 0, "Int")
            if rc != 0
                throw Error("sqlite exec failed (" rc "): " this.Err() " | " SubStr(sql, 1, 80))
            return DllCall(Sqlite.Fn("sqlite3_changes"), "Ptr", this.db, "Int")
        }
        this.Query(sql, params)
        return DllCall(Sqlite.Fn("sqlite3_changes"), "Ptr", this.db, "Int")
    }

    ; Returns an array of rows; each row is an array of strings (integers come back as strings too).
    Query(sql, params := []) {
        rc := DllCall(Sqlite.Fn("sqlite3_prepare16_v2"), "Ptr", this.db, "Str", sql, "Int", -1, "Ptr*", &st := 0, "Ptr", 0, "Int")
        if rc != 0
            throw Error("sqlite prepare failed (" rc "): " this.Err() " | " SubStr(sql, 1, 80))
        rows := []
        try {
            for i, v in params {
                if v is Integer
                    DllCall(Sqlite.Fn("sqlite3_bind_int64"), "Ptr", st, "Int", i, "Int64", v)
                else
                    DllCall(Sqlite.Fn("sqlite3_bind_text16"), "Ptr", st, "Int", i, "Str", String(v), "Int", -1, "Ptr", -1)
            }
            n := DllCall(Sqlite.Fn("sqlite3_column_count"), "Ptr", st, "Int")
            loop {
                rc := DllCall(Sqlite.Fn("sqlite3_step"), "Ptr", st, "Int")
                if rc = 100 {
                    row := []
                    loop n {
                        p := DllCall(Sqlite.Fn("sqlite3_column_text16"), "Ptr", st, "Int", A_Index - 1, "Ptr")
                        row.Push(p ? StrGet(p, "UTF-16") : "")
                    }
                    rows.Push(row)
                } else if rc = 101
                    break
                else
                    throw Error("sqlite step failed (" rc "): " this.Err())
            }
        } finally {
            DllCall(Sqlite.Fn("sqlite3_finalize"), "Ptr", st)
        }
        return rows
    }

    Begin() => this.Exec("BEGIN IMMEDIATE;")
    Commit() => this.Exec("COMMIT;")
    Rollback() {
        try this.Exec("ROLLBACK;")
    }
}
