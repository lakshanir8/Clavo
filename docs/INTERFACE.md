# Clavo engine interface (v0.1, draft)

The app's user-facing name is Clavo. Identifiers in this contract keep their build names for now: the hidden engine window `PromptPocketEngine`, the entry `PromptPocket.ahk`, the data dir `%APPDATA%\PromptPocket`.

The engine owns typing capture, caret position, ranking, clipboard save/restore and the paste.
A UI only renders. Launch headless: `AutoHotkey64.exe PromptPocket.ahk --headless --data <dir>`.

## Engine -> UI (stdout, one JSON object per line, UTF-8)
- `{"event":"ready","notes":N,"version":"0.1.0"}`
- `{"event":"results","query":"depl","selected":1,"x":812,"y":440,"items":[{"id","title","body","tags":[],"apps":[],"score"}]}`
  Sent on show and on every update. Stdout is unbuffered: the event for a keystroke is on stdout within ~30 ms. x,y = caret bottom-left, physical screen pixels (engine is per-monitor DPI aware).
  With `focusMode: "ghost"` a `results` may carry `"ghost":"rest of the top suggestion"`: render it as one inline grey line at the caret instead of the card. Tab still accepts, arrows still switch the selected item (the ghost follows the selection).
- `{"event":"caret","caretX":96,"caretY":121,"caretSrc":"gti"}` sent ~50 ms after a `results` event when the caret moved (the target app moves its caret after the key arrives, so the x,y in `results` can be stale). Same coordinate meaning as `results` x,y. Move the popup; items and selection are unchanged.
- `{"event":"hide"}`, `{"event":"select","selected":2,"id":"..."}`, `{"event":"paste","id":"...","erased":4}`
- `{"event":"dismiss"}`, `{"event":"paused"}`, `{"event":"resumed"}`, `{"event":"reloaded","notes":N}`
- `{"event":"focus","exe":"notepad.exe","src":"win32|msaa","mode":"popup|ghost"}` keyboard focus landed on an editable text field (typing/search bar) and focusMode loaded for it. Followed by a `results` (and log `show`) with an empty query: top notes by usage.
- `{"event":"focus-skip","reason":"password|readonly|excluded|self","exe":"..."}` a field was focused but detection refused it. Password and read-only fields, excluded apps and Clavo's own windows never load suggestions.
- `{"event":"theme","mode":"system|light|dark"}` (reply to `ready` command)
- `{"event":"error","message":"..."}`

## UI -> engine (WM_COPYDATA to the hidden window titled `PromptPocketEngine`, payload = one JSON line, UTF-16)
Use `DetectHiddenWindows`-equivalent: FindWindow(NULL, "PromptPocketEngine") works for hidden top-level windows.
- `{"cmd":"ready"}`, `{"cmd":"pick","id":"..."}` (mouse click), `{"cmd":"nav","index":2}` (1-based), `{"cmd":"close"}`
- `{"cmd":"pause"}`, `{"cmd":"resume"}`, `{"cmd":"reload"}`, `{"cmd":"quit"}`

## Notes storage (v0.2, SQLite) and manager commands
The engine owns `notes.db` (SQLite 3.46, WAL, FTS5 trigram index; `lib/sqlite3.dll`). The UI never opens the file.
First start: if `notes.json` exists it is imported (same validation as before) and renamed `notes.json.migrated`; `usage.json` likewise (`usage.json.migrated`). Nothing is deleted. With neither file, three sample notes are created.
Commands (WM_COPYDATA, same as above). Fields: `title`, `body` (alias `text`), `tags[]`, `apps[]`; `id` optional on add (engine generates).
- `{"cmd":"list-notes"}` -> `{"event":"notes","items":[{"id","title","body","tags":[],"apps":[],"uses":N,"last_used":"yyyyMMddHHmmss"|""}]}` (all notes, sorted by title then id)
- `{"cmd":"add-note","title":"..","body":"..","tags":[..],"apps":[..]}`
- `{"cmd":"update-note","id":"..", ...any of title/body/tags/apps}`
- `{"cmd":"delete-note","id":".."}` (hard delete; only send on an explicit user action)
- Each write answers `{"event":"note-ack","op":"add|update|delete","ok":1|0,"id":"..","error":".."}`; on ok=1 the engine also emits a fresh `notes` event. `ok` is a number (1/0).
- Errors: empty body, unknown id, duplicate id -> ok 0 with `error`.
- `{"cmd":"export-notes","path":"C:\\x\\notes.json"}` writes `{"notes":[{id,title,text,tags,apps}]}` -> `{"event":"file-ack","op":"export","ok":1,"path":"..","count":N}`
- `{"cmd":"import-notes","path":".."}` adds notes from such a file; existing ids are skipped (never overwritten); all-or-nothing -> `{"event":"file-ack","op":"import","ok":1,"added":N,"skipped":N}` then a fresh `notes` event. Errors: `ok":0,"error":".."`.
- `reload` and `reload-settings` (same thing) re-read settings.json and apply: theme, minChars, maxResults, triggerMode, triggerPrefix, focusMode, excludeApps, skipPasswordFields, clipboardRestoreMs, pauseHotkey (re-registered; a bad key keeps the old one). Answer: `{"event":"settings-reloaded","theme":".."}` then `{"event":"reloaded","notes":N}`. A broken settings.json keeps the running values and emits an `error` event. The native popup's own theme and row count apply on next start.

## Rules for the UI window
Non-activating (WS_EX_NOACTIVATE, TOOLWINDOW, TOPMOST). Focus must stay in the target app.
Keys (Tab/Shift+Tab accept, Up/Down, Esc) are handled by the engine, not the UI.

## CLI
`PromptPocket.ahk --data <dir> --search "text" [--app chrome.exe]` prints ranked JSON and exits.

## Data
`notes.json` (user edited), `usage.json` (engine written, atomic), `settings.json` (defaults written on first run).

## Typing-bar detection (settings.json `focusMode`)
`"off"` (only typing triggers suggestions) | `"popup"` (default: focusing a typing or search bar in any app loads the popup with the top notes, empty query) | `"ghost"` (same detection, but one inline ghost suggestion at the caret instead of the card; it completes the typed prefix when the note starts with it). Detection: Win32 edit classes first, MSAA (`oleacc`) fallback for browser-style apps, polled every 200 ms on focus change only. Password and read-only fields, `excludeApps` and Clavo's own windows are skipped.

## AI ghost (settings.json `ghostSource`)
With `focusMode: "ghost"`, `"ghostSource": "ai"` replaces the notes ghost with a completion from a local llama.cpp server (`llama-server`, default `aiEndpoint` `http://127.0.0.1:8089`). The user types at least `minChars`, the engine waits `aiDebounceMs` after the last keystroke, then POSTs `/completion` (async; typing never blocks; a new request cancels the old one). The prompt is the field text (Win32 control text or MSAA accValue, capped to the last `aiContextChars`) plus the typed text; the reply is capped at `aiMaxWords` words and shown as one inline grey line at the caret. Tab pastes typed text + ghost. If the server is missing, slow past `aiTimeoutMs`, or returns nothing, the engine stays silent; the notes ghost (`ghostSource: "notes"`, the default) is unaffected. Context, prompts and completions live in memory only and are never logged (events carry lengths and timings only). Password, read-only and excluded-app fields never reach the model.

Recommended model: Qwen2.5-1.5B-Instruct Q4_K_M (Apache-2.0, 1.12 GB) under
`llama-server` with `-c 2048`. Measured on a CPU-only Windows runner: median
1.7 s per ghost at about 31 tok/s, about 1.7 GB of memory at load. A 0.5B
model is roughly twice as fast and noticeably weaker. Qwen2.5-Coder-1.5B is
not recommended: it repeated the instruction text into 16 of 24 ghost
samples against 0 of 24 for the Instruct model. The model is not a code
setting - point `aiEndpoint` at whichever local `llama-server` is running.
Events: `{"event":"ai-context","chars":N}` (field text captured on focus), `{"event":"ai-request","chars":N,"ctxChars":N}`, `{"event":"ai-ghost","ms":N,"tps":N.N,"len":N,"caretX":..,"caretY":..}` (request-to-ghost ms and server tokens/sec), `{"event":"ai-error","message":"..","ms":N}`. Accept logs `{"event":"paste","id":"ai","erased":N}`.
A UI may push surrounding page context with `{"cmd":"ai-context","text":".."}` (kept in memory, capped to `aiContextChars`, replaced per push).

## Model layer and in-place actions (added Dec 17, 2026, branch engine/models-and-in-place-actions)

Commands a UI may send, in addition to the ones above:

```json
{"cmd":"action","name":"rewrite|expand|shorten|fill","instruction":"optional text for fill"}
{"cmd":"undo"}
{"cmd":"set-key","key":"..."}      // stored with DPAPI, never echoed back, never logged
{"cmd":"clear-key"}
{"cmd":"key-status"}               // -> key-status event
{"cmd":"model-status"}             // -> model-status event
{"cmd":"actions"}                  // -> actions event
```

Events the engine emits:

```json
{"event":"action-request","name":"rewrite","route":"local|key","api":"llamacpp|openai|anthropic","src":"selection|none","inChars":42,"readMs":18}
{"event":"action","name":"rewrite","ok":1,"src":"selection","inChars":42,"outChars":45,"readMs":18,"modelMs":940,"applyMs":9,"ms":968,"route":"local","api":"llamacpp","undo":1}
{"event":"action-refused","name":"rewrite","reason":"password|readonly|excluded|self|paused|busy|unknown|disabled|no-route|needs-selection|needs-instruction|too-long","detail":"...","inChars":0}
{"event":"action-error","name":"rewrite","message":"focus changed, nothing pasted|typed during the request, nothing pasted|empty reply|clipboard unavailable|http 401 - ...","ms":900}
{"event":"undo","ok":1,"how":"ctrl-z","name":"rewrite"}   // or ok:0 with reason nothing|expired|focus-changed|typed-since
{"event":"key-status","present":1,"bytes":312,"store":"dpapi"}
{"event":"key-set","ok":1,"bytes":312}                    // ok:0 carries an error; the key is never in it
{"event":"key-cleared","ok":1}
{"event":"model-status","route":"local","ok":1,"api":"llamacpp","base":"http://127.0.0.1:8089","model":"","keyPresent":0,"keyBytes":0,"pollMs":25,"actions":[{"name":"rewrite","label":"Rewrite","mode":"replace","needs":"selection"}]}
{"event":"ai-request", ... ,"route":"local","api":"llamacpp"}   // route/api added; "why" when there is no usable route
{"event":"ai-error","message":"...","ms":900,"route":"key"}
```

No event carries field text, a prompt, a reply or a key: only lengths, timings
and reasons. The key's presence is reported, never its value.
