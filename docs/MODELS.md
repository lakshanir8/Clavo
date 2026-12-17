# The model layer: two routes, no third

Clavo runs a model for two jobs: the inline ghost (what to type next) and the
in-place actions (rewrite, expand, shorten, fill). Both go through one client
(`src/Model.ahk`) that can reach a model in exactly two ways.

| Route | What it is | Account | Network | Bill |
| --- | --- | --- | --- | --- |
| `local` (default) | a model on this machine | none | loopback only | none |
| `key` | the user's own API key to a provider they already use | none with Clavo | that provider | theirs |

There is no Clavo account, no proxy, no relay, no cloud of ours. Clavo never
bills anyone and never sees a key.

## local

`aiEndpoint` (default `http://127.0.0.1:8089`) must be loopback; anything else
is refused with `the local route must be loopback` and no request is made.

- `localApi: "llamacpp"` (default): llama.cpp `llama-server`, `POST /completion`,
  ChatML prompt, the sampler fields the measured bench used.
- `localApi: "openai"`: Ollama, LM Studio or llama-server's own `/v1`, `POST
  /v1/chat/completions`, with `localModel` naming the model.

Starting a server, once:

```
llama-server -m qwen2.5-1.5b-instruct-q4_k_m.gguf --host 127.0.0.1 --port 8089 -c 2048 -t 4
```

Ollama is the same idea: `ollama serve` (port 11434), `localApi: "openai"`,
`localModel: "qwen2.5:1.5b"`.

## key

`modelRoute: "key"` uses `keyBase`, `keyModel`, `keyApi` and a key stored with
Windows DPAPI in `%APPDATA%\PromptPocket\secrets.dat` (current user, bound to
this app by an entropy value, never in `settings.json`, never logged, never on
a command line).

- `keyApi: "openai"` -> `POST {keyBase}/v1/chat/completions`, `Authorization: Bearer`.
  Covers OpenAI, Groq, OpenRouter, Together, DeepSeek, Mistral and anything else
  that speaks that shape. A `keyBase` already ending in `/v1` is not doubled.
- `keyApi: "anthropic"` -> `POST {keyBase}/v1/messages`, `x-api-key` plus
  `anthropic-version: 2023-06-01`, system prompt lifted to the top-level field.

Storing a key, without a window and without the key ever reaching the command
line or a log:

```
AutoHotkey64.exe PromptPocket.ahk --set-key-stdin < key.txt
AutoHotkey64.exe PromptPocket.ahk --key-status
```

or from a UI: `{"cmd":"set-key","key":"..."}`, `{"cmd":"clear-key"}`,
`{"cmd":"model-status"}` (presence and sizes only, never the value).

## In-place actions

| Action | Default hotkey | Works on | Does |
| --- | --- | --- | --- |
| rewrite | `Ctrl+Alt+R` | the selection | same meaning, better words |
| expand | `Ctrl+Alt+E` | the selection, or the caret | continues the text, 1-3 sentences |
| shorten | `Ctrl+Alt+S` | the selection | cuts words, keeps every fact |
| fill | `Ctrl+Alt+F` | the focused field | writes the field's content |
| undo | `Ctrl+Alt+Z` | the last action | the app's own undo, once |

Rules the code enforces, not just documents:

- Password and read-only fields, excluded apps and Clavo's own windows are
  refused before anything is read (`action-refused` with the reason).
- The selection is read with `Ctrl+C` on an explicit hotkey only, and the
  clipboard is put back immediately. Never on a keystroke.
- Nothing is pasted into a window the user has left, or over text they typed
  while the model was working (`action-error`, reason in the log).
- Undo is refused when the user has typed since, so it cannot eat their typing.
  The original text stays in memory until the next action.
- Nothing read from a field is logged or stored. Events carry lengths only.

Settings: `actionsEnabled`, `actionRewrite`, `actionExpand`, `actionShorten`,
`actionFill`, `actionUndo`, `actionMaxChars` (6000 default).

## What is measured, and how

`tests/perf-model.ahk` drives the real client through every route and dialect
and reports min / p50 / p95 / max request-to-reply ms plus the engine-only cost
(build body, parse reply, clean reply) in microseconds:

```
python3 bench/mock-model-server.py --port 8099 --delay-ms 40 --require-key --log mock.log
AutoHotkey64.exe tests\perf-model.ahk http://127.0.0.1:8099 15 tests\model-perf.json
```

Against the mock, the number is the engine's own overhead (no model). Against a
live `llama-server` or a provider, it is the whole path. `bench/run-model-bench.ps1`
does the Windows version with a real model. The async client polls every
`aiPollMs` (default 25), so it adds 0..25 ms of detection lag on top of the
server's own time; that floor is reported with every run.
