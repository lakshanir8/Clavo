#Requires AutoHotkey v2.0
; The user's own provider key, at rest.
; Windows DPAPI, current user, in <data>\secrets.dat. Never in settings.json, never in the
; log, never on a command line, never sent anywhere except the endpoint the user configured.
; Status reports presence and size only - there is no way to read a key back out of this
; class except for the one request that needs it.
;
; Protect/Unprotect are pure DPAPI wrappers and are unit-tested (tests/unit-model.ahk).

class Secret {
    static Entropy := "clavo-key-v1"     ; binds the blob to this app: another app's DPAPI blob will not open

    static Path(dataDir) => dataDir "\secrets.dat"

    ; DATA_BLOB { DWORD cbData; BYTE *pbData; } - 16 bytes on x64 (4 + 4 pad + 8)
    static Blob(buf, len) {
        b := Buffer(16, 0)
        NumPut("UInt", len, b, 0)
        NumPut("Ptr", buf ? buf.Ptr : 0, b, 8)
        return b
    }

    static EntropyBlob() {
        static blob := 0
        if !blob {
            s := Secret.Entropy
            n := StrPut(s, "UTF-8") - 1
            buf := Buffer(Max(n, 1), 0)
            StrPut(s, buf, "UTF-8")
            blob := Map("buf", buf, "blob", Secret.Blob(buf, n))
        }
        return blob["blob"]
    }

    ; Copy the returned DATA_BLOB into an owned Buffer and free the original.
    static TakeBlob(out) {
        len := NumGet(out, 0, "UInt")
        ptr := NumGet(out, 8, "Ptr")
        if !ptr || !len
            throw Error("DPAPI returned no data")
        buf := Buffer(len, 0)
        DllCall("RtlMoveMemory", "Ptr", buf, "Ptr", ptr, "Ptr", len)
        DllCall("kernel32\LocalFree", "Ptr", ptr)
        return buf
    }

    ; plaintext -> DPAPI blob (Buffer of raw bytes)
    static Protect(plain) {
        n := StrPut(plain, "UTF-8") - 1
        inBuf := Buffer(Max(n, 1), 0)
        if n
            StrPut(plain, inBuf, "UTF-8")
        inBlob := Secret.Blob(inBuf, n)
        out := Buffer(16, 0)
        ; CRYPTPROTECT_UI_FORBIDDEN = 0x1: never put up a prompt from a background app
        if !DllCall("crypt32\CryptProtectData", "Ptr", inBlob, "Ptr", 0, "Ptr", Secret.EntropyBlob(),
            "Ptr", 0, "Ptr", 0, "UInt", 0x1, "Ptr", out)
            throw Error("CryptProtectData failed, error " A_LastError)
        return Secret.TakeBlob(out)
    }

    ; DPAPI blob (Buffer + length) -> plaintext
    static Unprotect(buf, len) {
        if !buf || len < 1
            throw Error("empty secret")
        inBlob := Secret.Blob(buf, len)
        out := Buffer(16, 0)
        if !DllCall("crypt32\CryptUnprotectData", "Ptr", inBlob, "Ptr", 0, "Ptr", Secret.EntropyBlob(),
            "Ptr", 0, "Ptr", 0, "UInt", 0x1, "Ptr", out)
            throw Error("CryptUnprotectData failed, error " A_LastError)
        b := Secret.TakeBlob(out)
        n := b.Size
        while n > 0 && NumGet(b, n - 1, "UChar") = 0
            n--
        return StrGet(b, n, "UTF-8")
    }

    ; Store a key. Returns the protected size in bytes. Throws on any failure.
    static Set(dataDir, key) {
        key := Trim(String(key))
        if key = ""
            throw Error("key is empty")
        blob := Secret.Protect(key)
        DirCreate(dataDir)
        path := Secret.Path(dataDir)
        tmp := path ".tmp"
        f := FileOpen(tmp, "w", "UTF-8-RAW")
        if !f
            throw Error("cannot write " tmp)
        f.RawWrite(blob, blob.Size)
        f.Close()
        if FileExist(path)
            FileDelete(path)
        FileMove(tmp, path)
        return blob.Size
    }

    ; The key, or "" when there is none or it cannot be opened (another user's profile,
    ; a copied data folder). Never throws: a broken secret must not stop Clavo.
    static Get(dataDir) {
        path := Secret.Path(dataDir)
        if !FileExist(path)
            return ""
        try {
            f := FileOpen(path, "r", "UTF-8-RAW")
            size := f.Length
            buf := Buffer(size, 0)
            f.RawRead(buf, size)
            f.Close()
            return Secret.Unprotect(buf, size)
        } catch {
            return ""
        }
    }

    static Status(dataDir) {
        path := Secret.Path(dataDir)
        present := FileExist(path) ? 1 : 0
        bytes := 0
        if present {
            try {
                f := FileOpen(path, "r", "UTF-8-RAW")
                bytes := f.Length
                f.Close()
            }
        }
        return Map("present", present, "bytes", bytes, "store", "dpapi")
    }

    static Clear(dataDir) {
        path := Secret.Path(dataDir)
        if FileExist(path)
            FileDelete(path)
        return !FileExist(path)
    }
}
