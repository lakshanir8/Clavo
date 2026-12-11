Clavo PC test package (AI ghost build)
======================================

This folder is a portable copy of Clavo. Nothing here installs itself and
nothing here needs admin rights. Delete the folder to undo everything except
Clavo's own notes file in %APPDATA%\PromptPocket.

WHAT IS IN HERE
  Clavo.exe            the app (self-contained, no .NET install needed)
  ui\                  the app's pages (must stay next to Clavo.exe)
  PromptPocket.ahk     the engine script
  src\                 engine modules (must stay next to PromptPocket.ahk)
  lib\sqlite3.dll      the notes database engine (must stay next to PromptPocket.ahk)
  AutoHotkey64.exe     the engine runner (AutoHotkey v2.0.19)
  start-clavo.cmd      double-click this to run Clavo
  README-PCTEST.txt    this file

STEP 1 - the local model (once, about 1.1 GB)
  Clavo's AI ghost talks to a model that runs on your own PC. Download these
  two files into one folder, for example C:\clavo-model:

  llama-server (llama.cpp, CPU build for Windows x64):
    https://github.com/ggml-org/llama.cpp/releases/download/b13107/llama-b13107-bin-win-cpu-x64.zip
    Unzip it. You need llama-server.exe and the .dll files that come with it,
    all in the same folder.

  The model (Qwen2.5-1.5B-Instruct Q4_K_M, Apache-2.0):
    https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/main/qwen2.5-1.5b-instruct-q4_k_m.gguf

STEP 2 - start the model server (leave this window open)
  Open a Command Prompt in that folder and run, all on one line:

    llama-server.exe -m qwen2.5-1.5b-instruct-q4_k_m.gguf --host 127.0.0.1 --port 8089 -c 2048 -t 4

  Wait for a line that says the server is listening on 127.0.0.1:8089.
  This is local only: the model cannot reach the internet and your text never
  leaves the PC.

STEP 3 - start Clavo
  Double-click start-clavo.cmd. Clavo appears in the system tray.

STEP 4 - turn the AI ghost on
  Right-click the tray icon, choose Open Clavo, open Settings, and set
  Ghost source to "ai". Leave the endpoint at http://127.0.0.1:8089.
  Save. (The default is "notes", the old notes-matching ghost.)

STEP 5 - try it
  Open Notepad and type a sentence, then stop for a moment. A grey
  continuation appears at the caret. Press Tab to accept it, Esc to dismiss.
  Try it in a browser text box too.

WHAT TO EXPECT
  The ghost takes about 1.5-2 seconds to appear on a CPU-only PC, and the
  model holds about 1.7 GB of memory while it runs. Password fields never
  send anything to the model and never show a ghost.

IF SOMETHING IS WRONG
  No ghost at all: check the server window is still open, and that the
  Settings endpoint matches the port in STEP 2.
  The manager window is blank: install the free Microsoft Edge WebView2
  Runtime from Microsoft, then reopen Clavo.
  Clavo does not start: run start-clavo.cmd from a Command Prompt and read
  the message.
