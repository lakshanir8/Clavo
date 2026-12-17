#Requires AutoHotkey v2.0
; The inline ghost: what the model is asked to continue, and how its reply is shaped.
; Pure functions only - the HTTP transport lives in src/Model.ahk (AiClient), which the
; ghost and the in-place actions share.

class AiGhost {
    static SystemLine(maxWords) => "You continue text the user is still typing. Write NEW words that follow on from the last word they typed. "
        . "Never repeat the text so far or the context: the reader has already read those words. At most " maxWords " words, one line, no labels, no quotes, no explanation."

    ; Two worked examples. Qwen2.5-Instruct is a chat model: a bare prompt makes it echo the
    ; input or the instruction and ramble past maxWords (bench/ab-prompts.json, 24 prompts,
    ; 0.5B: echo 13/24 -> 0/24, prompt leakage 2/24 -> 0/24, median 2.7 s -> 1.0 s).
    static Examples() => [
        Map("role", "user", "content", "Context: The courier collects the samples on Monday.`nText so far: I have packed everything and"),
        Map("role", "assistant", "content", "will send you the tracking number once it is picked up."),
        Map("role", "user", "content", "Text so far: Grocery list: coffee, milk,"),
        Map("role", "assistant", "content", "eggs, bread and the oat flour Ravi likes.")
    ]

    static Messages(context, typed, maxWords) {
        live := ""
        if context != ""
            live .= "Context: " context "`n"
        live .= "Text so far: " typed
        out := [Map("role", "system", "content", AiGhost.SystemLine(maxWords))]
        for m in AiGhost.Examples()
            out.Push(m)
        out.Push(Map("role", "user", "content", live))
        return out
    }

    ; ChatML for llama.cpp /completion. Byte-identical to what bench/run-ab.ps1 sends, so the
    ; numbers on record still describe this path; tests/unit-model.ahk pins the bytes.
    static BuildPrompt(context, typed, maxWords) => Model.ChatML(AiGhost.Messages(context, typed, maxWords))

    ; Display/paste joining: a space unless the typed text ends in space or the
    ; continuation starts with space or punctuation.
    static JoinTyped(typed, cont) {
        if typed = "" || cont = ""
            return cont
        last := SubStr(typed, -1)
        first := SubStr(cont, 1, 1)
        if last = " " || last = "`n" || first = " " || InStr(".,;:!?)]}'`"-", first)
            return cont
        return " " cont
    }

    ; One line, unquoted, capped at maxWords words; "" when nothing usable came back.
    static CleanCompletion(raw, maxWords) {
        s := Trim(StrReplace(StrReplace(String(raw), "`r", ""), "`n", " "), " `t")
        s := Trim(s, '"')
        if s = ""
            return ""
        words := StrSplit(s, " ")
        if words.Length > maxWords {
            s := ""
            loop maxWords
                s .= (A_Index = 1 ? "" : " ") words[A_Index]
        }
        return s
    }
}
