#Requires AutoHotkey v2.0
; Minimal strict JSON parser/serializer. Objects -> Map, arrays -> Array, null -> "".
; Booleans parse to 1/0 (AHK has no boolean type); the engine only stores strings and numbers.

class Json {
    static Parse(text) => JsonParser(text).Run()

    static Stringify(v, indent := "", step := "  ") {
        if v is Map {
            if v.Count = 0
                return "{}"
            out := "", inner := indent step, nl := step = "" ? "" : "`n"
            for k, val in v
                out .= (out = "" ? "" : "," nl) inner Json.Quote(String(k)) (step = "" ? ":" : ": ") Json.Stringify(val, inner, step)
            return "{" nl out nl indent "}"
        }
        if v is Array {
            if v.Length = 0
                return "[]"
            out := "", inner := indent step, nl := step = "" ? "" : "`n"
            for val in v
                out .= (out = "" ? "" : "," nl) inner Json.Stringify(val, inner, step)
            return "[" nl out nl indent "]"
        }
        if v is Number
            return String(v)
        return Json.Quote(String(v))
    }

    static Quote(s) {
        s := StrReplace(s, "\", "\\")
        s := StrReplace(s, '"', '\"')
        s := StrReplace(s, "`n", "\n")
        s := StrReplace(s, "`r", "\r")
        s := StrReplace(s, "`t", "\t")
        s := StrReplace(s, "`b", "\b")
        s := StrReplace(s, "`f", "\f")
        return '"' s '"'
    }
}

class JsonParser {
    __New(text) {
        this.s := text
        this.r := &text      ; read through the VarRef so big strings are not copied on every access
        this.n := StrLen(text)
        this.i := 1
        this.bs := 0
        if this.n && Ord(text) = 0xFEFF
            this.i := 2
    }

    Run() {
        v := this.Val()
        this.Ws()
        if this.i <= this.n
            this.Fail("unexpected data after value")
        return v
    }

    Fail(msg) {
        line := 1
        pos := 1
        while (p := InStr(%this.r%, "`n", , pos)) && p < this.i {
            line++
            pos := p + 1
        }
        throw Error("JSON error (line " line "): " msg)
    }

    Ws() {
        while this.i <= this.n && InStr(" `t`r`n", SubStr(%this.r%, this.i, 1))
            this.i++
    }

    Val() {
        this.Ws()
        if this.i > this.n
            this.Fail("unexpected end")
        c := SubStr(%this.r%, this.i, 1)
        if c = "{"
            return this.Obj()
        if c = "["
            return this.Arr()
        if c = '"'
            return this.Str()
        if SubStr(%this.r%, this.i, 4) = "true" {
            this.i += 4
            return 1
        }
        if SubStr(%this.r%, this.i, 5) = "false" {
            this.i += 5
            return 0
        }
        if SubStr(%this.r%, this.i, 4) = "null" {
            this.i += 4
            return ""
        }
        if RegExMatch(%this.r%, "A)-?\d+(\.\d+)?([eE][+-]?\d+)?", &m, this.i) {
            this.i += m.Len
            return Number(m[0])
        }
        this.Fail("unexpected character '" c "'")
    }

    Obj() {
        this.i++
        m := Map()
        this.Ws()
        if SubStr(%this.r%, this.i, 1) = "}" {
            this.i++
            return m
        }
        loop {
            this.Ws()
            if SubStr(%this.r%, this.i, 1) != '"'
                this.Fail("object key must be a string")
            k := this.Str()
            this.Ws()
            if SubStr(%this.r%, this.i, 1) != ":"
                this.Fail("expected ':'")
            this.i++
            m[k] := this.Val()
            this.Ws()
            c := SubStr(%this.r%, this.i, 1)
            this.i++
            if c = "}"
                return m
            if c != ","
                this.Fail("expected ',' or '}'")
        }
    }

    Arr() {
        this.i++
        a := []
        this.Ws()
        if SubStr(%this.r%, this.i, 1) = "]" {
            this.i++
            return a
        }
        loop {
            a.Push(this.Val())
            this.Ws()
            c := SubStr(%this.r%, this.i, 1)
            this.i++
            if c = "]"
                return a
            if c != ","
                this.Fail("expected ',' or ']'")
        }
    }

    Str() {
        this.i++
        out := ""
        loop {
            if this.i > this.n
                this.Fail("unterminated string")
            q := InStr(%this.r%, '"', true, this.i)
            if this.bs != -1 && this.bs < this.i      ; cached position of the next backslash (avoids O(n^2) scans)
                this.bs := InStr(%this.r%, "\", true, this.i) || -1
            b := this.bs = -1 ? 0 : this.bs
            if !q
                this.Fail("unterminated string")
            if !b || q < b {
                out .= SubStr(%this.r%, this.i, q - this.i)
                this.i := q + 1
                return out
            }
            out .= SubStr(%this.r%, this.i, b - this.i)
            e := SubStr(%this.r%, b + 1, 1)
            this.i := b + 2
            switch e {
                case '"': out .= '"'
                case "\": out .= "\"
                case "/": out .= "/"
                case "n": out .= "`n"
                case "r": out .= "`r"
                case "t": out .= "`t"
                case "b": out .= "`b"
                case "f": out .= "`f"
                case "u":
                    hex := SubStr(%this.r%, this.i, 4)
                    if !RegExMatch(hex, "^[0-9A-Fa-f]{4}$")
                        this.Fail("bad \u escape")
                    out .= Chr(Integer("0x" hex))
                    this.i += 4
                default:
                    this.Fail("bad escape \" e)
            }
        }
    }
}
