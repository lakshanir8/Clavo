# Clavo

A floating snippet popup for Windows. Type anywhere; a rounded card follows the
caret with your matching notes, links and prompts; Tab pastes the top match.

Named Clavo (Tel 71689090). Code identifiers keep their build names for now:
the engine entry `PromptPocket.ahk`, the hidden engine window
`PromptPocketEngine`, the data dir `%APPDATA%\PromptPocket`, the repo name.

Two parts, built in parallel and merged on branch `plan-ab`:

| Part | Tech | Owns |
| --- | --- | --- |
| Engine (plan A) | AutoHotkey v2 | keyboard, caret tracking, matching, per-app rules, clipboard save/restore, paste |
| Popup UI + shell (plan B) | HTML/CSS/JS in a C# WinForms + WebView2 shell | rendering, window, theme |

The contract between them is [docs/INTERFACE.md](docs/INTERFACE.md): NDJSON on
the engine's stdout one way, `WM_COPYDATA` to the hidden engine window the
other. Free tools only.

## Layout

- `PromptPocket.ahk`, `src/` - engine entry and modules
- `ui/` - popup web UI (Cadence design language, system light/dark, no network)
- `shell/` - `Clavo.exe`: frameless, non-activating, always-on-top
  transparent WebView2 window that hosts `ui/` and bridges the engine
- `sample/` - test notes (trigger words "depl", "alpha")
- `tests/` - engine unit tests, engine end-to-end (Notepad, real keys),
  shell+engine integration test
- `driver/` - NotepadDemo harness (stands in for the engine when testing the
  shell alone)
- `docs/` - interface contract
- `.github/workflows/` - one lean Windows CI job

## Build

```
dotnet publish shell/PromptPocket.Shell.csproj -c Release -r win-x64 --self-contained true -p:PublishSingleFile=true -o out
xcopy ui out\ui /E /I
```

Requires .NET 8 SDK and the WebView2 runtime (preinstalled on Windows 10/11).

## Run

```
Clavo.exe --engine path\to\AutoHotkey64.exe --engine-args "PromptPocket.ahk --headless --data <dir>"
Clavo.exe --demo      # scripted demo, no engine
```

Engine alone: `AutoHotkey64.exe PromptPocket.ahk` (data in `%APPDATA%\PromptPocket`:
notes.json, settings.json, usage.json).

### Engine SQLite store (plan-a-engine 85b7df8, CI run 47756037123, green) - merged into plan-ab

Proven on a GitHub Windows runner:
- unit tests: failed=0 (migration, FTS sync, CRUD, bad JSON, LIKE path, usage)
- 10,000 notes: open+migrate 4082 ms (one-time), reopen 1.7 ms
- per-keystroke match: 46-51 ms avg (5 results); no-match 0.1 ms; 2-char LIKE path 11.7 ms
- CRUD round trip: add 2.5 ms, update 0.4 ms, delete 1.7 ms
- Notepad e2e (real keys, recording): all PASS with the SQLite store

Not proven there: list-notes/add-note/update-note/delete-note over the headless CLI with note-ack events, real physical keyboard, SmartScreen, password-field skip in browsers.

## Test

CI builds the shell and runs everything on `windows-latest` in one job:
engine unit tests, then the integration test (`tests/integration-ui.ahk`):
real Notepad, the real engine driving the real shell popup, typed trigger
"depl", Tab paste asserted in Notepad, Esc dismiss, screen frames uploaded as
artifacts. `tests/e2e-focus.ahk` covers typing-bar detection (focus loads the
popup or the ghost per focusMode; password and read-only fields skipped).

## Design

Cadence design language (tokens from the Cadence UI demo): warm neutrals,
orange brand accent (#C4421B light / #FF7A4D dark), 24px card radius, layered
soft shadows, Inter/Nunito/Geist Mono stacks. Light/dark follows the system.

## Status (milestone log, newest first)

### M16 - Model layer: two routes, and actions that finish the job (Dec 17, 2026) - branch `engine/models-and-in-place-actions`
- Models, both routes and no third: `local` (a model on this machine, loopback
  only, no account, no key, no network, no bill) is the default; `key` (the
  user's own API key to any OpenAI-compatible provider, or Anthropic) is the
  second. Three dialects: llama.cpp `/completion`, OpenAI `/v1/chat/completions`
  (also covers Ollama and LM Studio), Anthropic `/v1/messages`. A non-loopback
  address on the local route is refused in code, not by convention.
- The key is DPAPI-protected (current user, app-bound entropy) in
  `%APPDATA%\PromptPocket\secrets.dat`: never in settings.json, never in the
  log, never on a command line. `--set-key-stdin` / `--key-status` and the
  `set-key` / `model-status` commands report presence and sizes only.
- In-place actions instead of suggestions: rewrite, expand, shorten, fill, each
  with a hotkey and an undo. They act on the selection or the caret, refuse
  password/read-only/excluded fields before reading anything, never paste into a
  window the user has left, never paste over text typed during the request, and
  refuse undo once the user has typed (so it cannot eat their typing).
- Latency is measured, not claimed: `tests/perf-model.ahk` drives the real
  client through every route and dialect and reports min/p50/p95/max plus the
  engine-only cost in microseconds; `bench/mock-model-server.py` gives it a
  server with no model, and `bench/run-model-bench.ps1` runs it against a real
  `llama-server` on Windows. The async client's poll interval (`aiPollMs`, 25 ms)
  is reported as the floor it adds.
- The ghost prompt is byte-identical to the measured one: `AiGhost.BuildPrompt`
  now renders from `AiGhost.Messages`, and a unit test pins the exact bytes.
- Release gap: GPL-3.0 `LICENSE` added (the lakshanir8 standard), and
  `installer/Clavo.nsi` + `installer/build.ps1` build a per-user NSIS installer
  (no admin prompt, Start-menu shortcut, optional autostart, uninstaller that
  keeps the user's data).
- Proven: `tests/unit-model.ahk` 92 of 92 (routes, urls, headers, bodies, replies,
  action messages/clean/apply, DPAPI round trip, the key is not on disk in the
  clear, settings clamps) and `tests/unit-engine.ahk` 20 of 20 (the engine built
  the way the app builds it, then model-status, set-key, key-status, clear-key,
  the refusals and undo through it), both on a Windows-API runtime. Protocol
  conformance against the mock server: the engine sends prompt/n_predict/
  stream:false to `/completion` and is answered 200.
- First push was broken and CI caught it: every start threw "Property is
  read-only" at Engine.ahk line 27, because `__New` assigned `this.dataDir`
  while a `DataDir()` method existed, and a method is a read-only property in
  AHK v2. The method is now `DataFolder()`. `tests/unit.ahk` would have caught
  it too (it constructs the engine, and an unhandled error opens a modal
  dialog); it was not caught before the push because that suite hung and the
  hang was blamed on the sandbox instead of being read as a signal. The app's
  own construction path now has its own named checks.
- Not proven: nothing here has run on a real Windows PC or with a real model;
  the latency numbers need a Windows run (CI step added); the installer is
  written but not built or run; the action hotkeys and the selection read have
  not been exercised against a real edit control.

### M15 - AI ghost companion: local LLM completions (Dec 10, 2026) - pushed, CI run 48398990785 green
- New setting `ghostSource`: `notes` (default, unchanged behavior) or `ai`.
  In AI mode the ghost text comes from a local model instead of the notes
  store; the notes ghost stays the fallback.
- Stack: llama.cpp (MIT) `llama-server` sidecar + Qwen2.5-1.5B-Instruct
  Q4_K_M (Apache-2.0, 1.12 GB on disk, ~1.7 GB RAM at load) - picked for
  CPU-only PCs with 8 GB RAM and no GPU. The model is not bundled: the app
  talks to whichever `llama-server` the user runs, so the model is a
  download, not part of the build.
- Model choice is measured, not assumed (runs 48543121883 and 48544838490,
  `bench/run-ab.ps1`, 24 prose prompts per model on a CPU-only Windows
  runner, same request shape as the client): 1.5B-Instruct vs 1.5B-Coder.
  Speed was a tie (median 1.57-1.67 s vs 1.51-1.59 s per ghost, ~31 tok/s,
  peak RAM 1744 vs 1759 MB). Coder lost on output: it repeated the
  instruction line into 16 of 24 visible ghosts against 0 of 24 for
  Instruct. Instruct is the default.
- Context: the C# shell pushes surrounding text via UIA (bounded: 1200
  chars / 300 elements / depth 3, memory only, never logged or stored);
  Win32 fields are read by the engine directly. Password fields are never
  read and never trigger a request.
- Engine: async WinHTTP client (60 ms polling; COM events are unsupported
  on some machines), debounce + stale-request guards, request body built
  with literal JSON booleans (AHK has no boolean type).
- Proven in CI on a GitHub Windows runner (CPU only) with the 0.5B model:
  keystroke-to-ghost 1312 ms end to end in Notepad, request-to-ghost 750 ms
  at 38.7 tok/s, server peak 516 MB; Tab accepts the ghost; a password
  field produces no request and no ghost. Unit 93/0, 10k-notes speed,
  focus-detect, integration, tray and manager selftests all green. The
  `ai-ghost` CI job now proves the 1.5B default.
- PC-test package: the `windows` job uploads `clavo-pc-test.zip` (Clavo.exe,
  ui/, PromptPocket.ahk, src/, lib/sqlite3.dll, AutoHotkey64.exe,
  start-clavo.cmd, README-PCTEST.txt) so the app runs from a folder without
  installing. The smoke test runs the launcher on a clean data folder and
  requires `notes.db` to appear, so a package missing `lib/sqlite3.dll`
  fails CI instead of hanging behind an error dialog.
- Not tested: Lakshan's own PC, UIA context end to end with a real browser,
  completion quality bar.
- No release, no merge to main; branch `ai-ghost`, PR to `plan-ab` only.

### M14 - Typing-bar detection: popup or inline ghost on field focus (Dec 9, 2026) - pushed
- The engine watches keyboard focus (200 ms poll, acts only on focus change):
  any editable text field - a typing bar or a search bar - loads Clavo before
  you type. Detection: Win32 edit classes first (Edit, RichEdit family,
  Scintilla), MSAA (`oleacc`) fallback for browser-style apps (role
  ROLE_SYSTEM_TEXT). New module `src/Focus.ahk`.
- `settings.json` `focusMode` picks what loads (manager Settings tab has the
  same choice): `"popup"` (default) opens the popup with the top notes by
  usage (empty query); `"ghost"` shows one inline grey suggestion at the
  caret that completes the typed prefix, Tab accepts, arrows switch matches;
  `"off"` disables detection. Unknown values are coerced to off.
- Ghost rendering: native presenter overlays click-through grey text at the
  caret; the WebView2 popup renders a single ghost line (results event gains
  an optional `"ghost"` field; see docs/INTERFACE.md).
- Skips, always: password fields (Win32 ES_PASSWORD and MSAA PROTECTED state,
  on top of the existing skipPasswordFields check), read-only fields,
  excludeApps, and Clavo's own windows. Logged as `focus-skip` events.
- Proven: CI run 48256926777 (unit: classifiers, focusMode parsing, ghost text;
  e2e-focus: focus -> browse popup, Tab paste with nothing typed, password
  and read-only fields skipped, ghost prefix completion, off mode silent).
- Not proven: MSAA detection inside real Chrome/Edge/Start-menu search bars
  (CI covers native Win32 fields); the native ghost overlay's visual look on
  a real machine; browser password fields (excluded by state bit, untested
  against a live browser).

### Pass 2 - cleanup remainder, demo video refreshed (Dec 7, 2026) - pushed
- Line-by-line review of the remaining UI files: popup.js, index.html,
  popup.css, manager.js, manager.css, tempo-bridge.js (vendored bundle,
  NOTICE-covered).
- Bugs found and fixed:
  - popup.js capped the list at 5 rows while the engine can return up to 10
    (settings maxResults 1..10) - rows 6+ were invisible. MAX_ROWS now 10.
  - manager.css used Cadence-demo token names that popup.css never defines
    (--paper, --ink-1, --font-display). Body background silently fell back to
    light even in dark theme; brand font silently inherited. Mapped to the
    real tokens (--canvas, --ink, --font-round).
  - manager Delete button sent a hard delete-note with no confirmation; now
    asks "This cannot be undone" first.
  - manager.js header comment still described the pre-M13 notes.json design.
  - popup.css: one dead selector removed.
- demo-video.yml and the ci.yml e2e step now record with a fixed -t and let
  ffmpeg exit on its own (the old force-kill corrupted raw.mp4's header -
  run 47782858910). Engine-only e2e step restored to ci.yml.
- Proven: CI run 47784847914 green (unit, CLI smoke, engine-only e2e,
  Notepad integration, tray selftest); demo-video run 47784847937 green,
  promptpocket-demo.mp4 verified frame by frame (popup beats, paste into
  Notepad, manager window with tabs and notes).
- Not proven: the manager window paints blank for ~2s on open on the CI
  runner while WebView2 initializes; real keyboard session.

### M13 - Engine contract wired into the manager (Dec 7, 2026) - pushed
- Merged plan-a-engine 85b7df8 (SQLite store, reload-settings, export/import
  notes) into plan-ab. Conflicts resolved: ci.yml rebuilt as a deliberate
  union (engine unit tests + 10k-note speed check + CLI smoke kept; the
  engine branch's ffmpeg e2e step dropped - the shell integration test covers
  Notepad end-to-end), NOTICE union, README union, INTERFACE naming line kept.
- Manager data layer swapped off notes.json onto the engine's commands:
  list-notes (cached in the shell, forwarded to the UI with body renamed to
  text), whole-list saves diffed in the shell into add/update/delete-note
  commands, note-ack tracked per op; notes events refresh the list after
  every write. Import/Export buttons now ask the engine through native
  Save/Open file dialogs; the engine's file-ack drives the status line
  (import skips existing ids, all-or-nothing).
- Settings save now ends with reload-settings; the ack is the engine's
  settings-reloaded event. UI copy: "Settings saved and applied" (popup theme
  and row count fully apply on next start, per the contract).
- CI: mgr selftest now asserts saved/settings/export/import all true plus
  engine reloaded; export round trip checks the exported file really contains
  the ci-selftest note, then imports it back (all ids skipped).
- Proven: CI run 47784484201 on lakshanir8/Clavo - mgr selftest
  opened/saved/settings/export/import all true; shell log shows note-ack,
  settings_saved, exported count:5, imported added:0 skipped:5; engine unit
  tests, 10k-note speed check, CLI smoke, Notepad integration and tray
  selftest all green. (First M13 run 47783751253 went red on a shell stdout
  reader bug: the BeginInvoke closure captured the loop variable, so two
  back-to-back engine lines lost the first and duplicated the second -
  note-ack and settings-reloaded never landed. Fixed in 22648ef.)
- Not proven: list-notes/add/update/delete under a real keyboard session,
  file dialogs on a real PC, SmartScreen.

### M12 - Help tab, import/export, sort, duplicate (Dec 7, 2026) - pushed
- Asked for by Lakshan (Tel 72084787): "Add settings, help docs and other
  necessary features and functions in the page."
- Help tab in the manager: how the popup works, trigger modes, managing notes,
  shortcuts, FAQ (storage location, exclusions, privacy), About (version,
  shell/engine, NOTICE credits). All sections render client-side.
- Notes tab toolbar: sort (default / newest first / title A-Z, newest parsed
  from the slug id timestamp), Export (downloads all notes as clavo-notes.json,
  the backup), Import (loads such a file; same-id notes replaced, others
  added, invalid entries skipped with a count, saved through the same
  validated shell path). Duplicate button on the edit form.
- manager.html#<tab> selects the initial tab; the CI selftest ends on #help
  so the captured frames prove the Help section renders.
- Bug found in pass 2 and fixed: the filter box had no event listener at all -
  typing in it never filtered the list (broken since M10).
- Proven: CI run 47782371528 on lakshanir8/Clavo - mgr_selftest
  opened/saved/settings all true; frames show the four tabs, the toolbar
  (filter, sort, Export, Import) and the settings-saved status. (The #help
  end-frame needed a cache-busting query - a fragment-only navigation does
  not re-run the page script; fixed when the demo video lands.)
- Not proven: export download dialog and import file picker on a real PC
  (WebView2 dialogs; CI saves through the shell path), Help/Settings tab look
  on a real PC.

### M11 - Settings section (S4) (Dec 7, 2026) - pushed
- The manager gains a Settings tab: theme, suggest-after characters, max
  results, trigger mode/prefix, pause hotkey, clipboard restore delay, skip
  password fields, excluded apps. The shell validates each value against the
  engine's keys and types (src/Settings.ahk), merges into settings.json
  atomically (unknown and plumbing keys like logFile/headless are preserved
  and never editable here), and acks the UI.
- The engine reads settings once at startup and its reload command only
  reloads notes, so the UI states that settings apply on the next Clavo start.
  (Having reload also apply settings is engine-side work.)
- CI: --selftest-mgr now also saves maxResults:7 through the real settings
  path and the job asserts "settings":true in the shell log.
- Proven: CI run 47781555005 on lakshanir8/Clavo - shell log shows
  manager settings_saved and mgr_selftest opened/saved/settings all true;
  engine log still shows reloaded notes:5; unit, Notepad integration and tray
  selftest green.
- Not proven: the settings form's look and interaction on a real PC (CI saves
  through the shell path without clicking the form); the engine applying
  changed settings without a restart.

### M10 - Manager window "Open Clavo" (S2) (Dec 7, 2026) - pushed
- A normal window (closable, not topmost) hosting ui/manager.html in the
  Cadence design language. Opens from the tray menu "Open Clavo" and from the
  popup footer's new "Open" button. Sections: Notes (filter, click to edit,
  delete) and Add (title, text, tags, per-app limit).
- v1 data flow: the shell owns notes.json - validates every note (string id +
  text), writes atomically (temp file then replace), sends the engine
  {"cmd":"reload"}, and forwards the engine's reloaded/error event back to the
  manager as a save ack. When the SQLite store lands (engine side), only this
  data layer swaps.
- The tray icon now draws a C (it still drew a P after the rename) and the exe
  has a real multi-size clavo.ico.
- CI: --selftest-mgr opens the real manager window against the real engine,
  saves a ci-selftest note through the real save path, and the job asserts the
  engine log shows reloaded and the shell log shows saved. Frames mgr_*.png
  uploaded.
- Proven: CI run 47780794727 on lakshanir8/Clavo - engine log shows reloaded
  (notes 4 to 5), shell log shows mgr_selftest opened/saved true, and the
  captured frames show the manager rendering the refreshed 5-note list.
  (First M10 run 47779634899 failed on a race in the selftest itself - it
  polled the save flag before the UI-thread save started; fixed in 77ee455.)
- Not proven: visual look of the manager on a real PC, the popup footer Open
  button click (the CI drives the shell path directly), Settings section (S4).

### M9 - Production-grade cleanup, pass 1 (Dec 7, 2026) - pushed
- Line-by-line review of shell/Program.cs (482 lines), ui/popup.js, ui/index.html,
  ui/popup.css, driver/NotepadDemo/Program.cs, tests and workflows.
- Bugs fixed:
  1. Dead command-file fallback in SendToEngine (the engine reads only
     WM_COPYDATA; the file was written and never read). Removed; a missing
     engine window now logs one shell_error instead.
  2. Tray icon leaked its bitmap and HICON. Both are now disposed/destroyed
     on exit.
  3. The pick command was built by string concatenation, so a note id
     containing a quote broke the JSON. Now serialized properly.
  4. The tray Pause/Resume state desynced when the engine was paused by its
     own hotkey. The shell now syncs on the engine's paused/resumed events.
  5. A malformed WebView2 message or an engine line without an "event" key
     could throw on the UI thread. Both are guarded now.
  6. Dead Options fields X/Y/Width and their --pos/--width flags removed.
  7. ui/popup.js: pick emitted without an id guard; fixed.
  8. Namespace and RootNamespace renamed to Clavo.Shell; CS8618 warning fixed.
     Build: 0 warnings, 0 errors.
- Kept deliberately: driver/NotepadDemo (superseded by the real-engine
  integration test, kept as a harness), TransparencyKey alongside the window
  region (harmless fallback), engine identifiers (PromptPocketEngine window).
- Proven: CI run 47779100534 on lakshanir8/Clavo (unit, Notepad integration,
  tray selftest all green).
- Not proven: paused/resumed sync from the engine's own hotkey (needs the
  engine to emit those on stdout; asserted only via the tray path), real PC.

### M8 - Tray icon + right-click menu (Dec 7, 2026) - pushed
- The shell now has a tray icon (placeholder drawn icon, a real .ico comes with
  the manager milestone). Right-click menu: Pause/Resume typing watch, Quit.
  These map to the engine's existing pause/resume/quit commands. This is the
  Cadence "menu-bar mark, right-click, Open" equivalent; "Open" arrives with
  the manager window (next milestone).
- CI proves the menu against the real engine without UI automation:
  --selftest-tray drives the real menu handlers; the job asserts the engine
  log shows paused/resumed and the shell log shows the quit action.
- Proven (CI run 47754770718, green): the selftest drove the real menu
  handlers; the engine log shows paused then resumed, and the shell log shows
  pause/resume/quit actions. The earlier run 47754461822 failed because
  PowerShell Start-Process does not quote array elements, so the engine lost
  --headless --data; fixed by quoting the value.
- Not proven: icon and menu appearance on a real PC with a real taskbar, and
  the "Open Clavo" item (comes with the manager window).

### M7 - Demo video (Dec 7, 2026) - pushed
- tests/demo-video.ahk: paced demo (real Notepad + real engine + real shell),
  slow keystrokes so each step is readable; .github/workflows/demo-video.yml
  records the desktop at 10 fps (gdigrab, frag moov), crops to the Notepad
  area, scales to 1280 wide, x264. Runs only when a commit message contains
  [video], keeping routine pushes lean.
- Proven (run 47743440821): popup follows the caret while "depl" is typed,
  Tab pastes, Down selects the second "alp" match and Tab pastes it, "zzz"
  shows nothing, Esc dismisses. The mp4 is ~150 KB for 27 s.
- Real vs scripted: the app (engine + shell + UI) is the real build and the
  Notepad is real; the keystrokes are synthetic (SendLevel 1), not a physical
  keyboard.

### M6 - Caret-follow + true rounded corners (Dec 7, 2026) - pushed
- Engine (6373cb2) merged into plan-ab: unbuffered stdout, one `results`
  event per keystroke, and a `caret` event ~50 ms later when the caret moves.
- Shell moves the popup on `caret` without touching items; integration test
  asserts it.
- Popup window is clipped to the card with a rounded SetWindowRgn region (the
  UI reports the card rect + radius in physical px). The color-key
  transparency left a black rectangle on the runner; the region clips cleanly.
  The outer drop shadow is replaced by an inset hairline ring, since a region
  clips anything outside the card.
- Proven (CI run 47741908841, green, real Notepad + real engine + real shell):
  placements 72 -> 104 -> 96 follow the caret per keystroke; query text in the
  UI matches the typed text each keystroke; frames show the card floating
  under the caret with clean rounded corners, no backdrop.
- Not proven: real physical keyboard, real PC (shadow rendering, other apps),
  SmartScreen, password-field skip in browsers.

### M5 - Plan A + Plan B merge (Dec 7, 2026) - pushed
- Branch `plan-ab` merges the engine (plan-a-engine) and the popup UI + shell
  (plan-b-ui). Shell adapted to the authoritative engine contract: UI-to-engine
  messages use `{"cmd":...}`; the shell launches the engine as its child via
  `--engine`/`--engine-args` and kills it on exit.
- One lean CI job: engine unit tests + shell publish + integration test with
  real Notepad and the real engine, frames uploaded.
- Proven (CI run 47740538104, green, real Notepad + real engine + real shell):
  engine ready through shell; engine caret x,y reaches the shell and the popup
  is placed at it (caret 72,129 -> popup 72,129, just below the typed text);
  popup window is visible; Tab pastes the top match into Notepad; Esc
  dismisses. Frames int_*.png in the run artifacts show the card under the caret.
- Bugs found by this run and fixed: (1) the shell form was never Show()n after
  the offscreen-park change, so the popup never appeared (earlier green runs
  only asserted size events, not visibility - my miss); (2) results arriving
  before the UI page finished loading were dropped, now replayed on UI ready.
- Open: the popup shows a rectangular backdrop (black on the runner) around the
  rounded card, the color-key transparency does not punch out there; engine
  stdout arrives in bursts and the query line in the UI can lag one keystroke
  behind (needs a per-keystroke results event from the engine); real physical
  keyboard session; SmartScreen; password-field skip in browsers.

### M4 - Notepad integration test + placement flip (Dec 7, 2026) - pushed
- driver/NotepadDemo: stands in for the plan-A engine in CI. Launches real
  Notepad, types real keystrokes (SendKeys), reads the live caret via Win32
  GetGUIThreadInfo, emits engine-contract NDJSON on stdout.
- Shell placement: popup parks at the caret's bottom-left, stays inside the
  working area, flips above the text line near the screen bottom so it never
  covers what is being typed.
- CI runs the shell with the harness and captures Notepad + popup frames.
- Proven (CI run 47736865713, green): real Notepad on the runner, "git" typed
  by real keystrokes, status bar shows Ln 1 Col 4; live caret read worked;
  popup rendered below the text line, over Notepad but not covering the typed
  text; frames notepad_*.png in the run artifacts.
- Not proven: runner keystrokes are synthesized (SendKeys), not a physical
  keyboard session - that proof still needs a real PC.

### M3 - Cadence design system (Dec 6, 2026) - pushed
- Tempo mascot with its real canvas animation, 7 poses (wave, plain, sleepy,
  celebrate, point, cool, chat), from the Cadence web demo bundle.
- Waving Tempo on the full-list view, sleeping Tempo in the empty state.
- Inter / Nunito / Geist Mono bundled as local woff2; Cadence 150ms motion on
  rows/chips; NOTICE with licenses (Cadence Apache-2.0, React MIT, fonts OFL,
  Lucide ISC).
- Proven: rendered + pixel-verified in headless Chromium, light and dark;
  animation verified by frame diff; all 7 poses render.
- Not proven: inside the real WebView2 shell on Windows.

### M2 - WebView2 shell + contract + CI (Dec 6, 2026) - pushed
- shell/: C# WinForms + WebView2, frameless non-activating topmost transparent
  window, per-monitor DPI aware; NDJSON from engine stdout, WM_COPYDATA back;
  --demo scripted session for CI.
- Proven: compiles clean (dotnet build Release, net8.0-windows).
- Not proven at the time: exe never run on Windows (covered by M4).

### M1 - Popup web UI (Dec 6, 2026) - pushed
- ui/: Cadence tokens, search field, rows with icon/title/body/tag chips,
  selection highlight, match highlight, empty state, footer hints, system
  light/dark, no network requests.
- Proven: rendered and visually verified in headless Chromium.

### Engine milestones (plan-a-engine branch)
- Unit tests: 28 of 28 pass (JSON, store validation, match
  anywhere/case-insensitive, per-app rules, usage ranking, settings).
- Engine end-to-end proven on GitHub's Windows runner (real Notepad, injected
  keys): popup trigger fires while typing, clipboard restored after paste,
  pause/resume hotkey works, no popup when nothing matches. Tab pastes and
  replaces the typed text, Down picks the second match, Esc dismisses without
  pasting (e2e 14 of 14 after a wrong log match in the test was fixed).
- Note: the test driver sends keys at SendLevel 1; AutoHotkey-generated input
  at level 0 cannot trigger another script's hook hotkeys, a test-harness fact,
  not a real-keyboard fact.
- Engine run 47741496925 (3b627aa): stdout is now unbuffered, one `results`
  event per keystroke (the earlier one-keystroke lag was stdout buffering),
  and a follow-up `caret` event re-reads the caret ~50 ms after each keystroke
  because the target app moves its caret after the key arrives (measured x
  moved 64 -> 96 after "DEPL"). The shell moves the popup on `caret`.

## Licence

GNU General Public License v3.0 - see [LICENSE](LICENSE). Clavo is free software:
it costs nothing, asks for no account, and runs the model on your own machine or
on your own key.

## Credits

Tempo mascot and the Cadence design language come from
[Cadence](https://github.com/ashwingopalsamy/Cadence) (Apache-2.0). Fonts:
Inter, Nunito, Geist Mono (all OFL). Icons: Lucide (ISC). See NOTICE.

### Team

By creator name &

### AI Teammates

Beyond the two human members, we work with AI teammates for development, research, and content.
