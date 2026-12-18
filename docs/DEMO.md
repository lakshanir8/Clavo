# Clavo: how to try it

This is the plain-language guide. No code, no settings files to edit by hand unless you want to.

## What it is

Clavo sits quietly in the background while you work. When you type in any app, a small card
appears with notes that match what you have typed so far. Press Tab and the top match is pasted
in for you.

It also does the job in place. Select some text, press a hotkey, and it is rewritten, made
longer, made shorter, or filled in for you, right where it is. Every one of those can be undone.

It needs no account, no sign-in and no internet. The model that does the rewriting runs on your
own machine.

## Starting it

Two ways, depending on what you have:

- **The installer**: run `Clavo-Setup-0.2.0.exe`, click Next a few times, then Finish. It
  installs for your user only, so it never asks for an administrator password. A "Clavo" entry
  appears in the Start menu. The last page of the installer has a tick box to start it.
- **The folder version**: open the `clavo-pc-test` folder and double-click `start-clavo.cmd`. It
  starts the app and its engine and opens the notes window. Nothing is installed, so if you do
  not like it you just close it and delete the folder.

When it is running you will see a small Clavo icon near the clock. Right-click it for pause,
resume and quit.

## What you should see

**The popup.** Open Notepad, type `depl`, and a card should appear next to the cursor with a note
called "Deploy command". Press Tab and it pastes. Press Esc and it goes away and leaves your
typing alone. It should follow the cursor as you keep typing, and it should never cover the line
you are typing on.

**The notes window.** Double-click the Clavo icon near the clock, or right-click it and choose
the manager. You get a list of notes, a box to edit one, and buttons to save, export and import.
Export writes your notes to a file you can keep or move to another machine.

**Rewriting in place.** This is the part worth trying first:

1. Type a sentence with a mistake in it, for example `this are a test`.
2. Select the sentence.
3. Press **Ctrl + Alt + R**.
4. After a moment the selected text is replaced with a better version, in the same place.

The other actions work the same way:

| Keys | What it does |
| --- | --- |
| Ctrl + Alt + R | Rewrite what you selected, same meaning, better words |
| Ctrl + Alt + E | Continue what you selected, or what you have typed so far |
| Ctrl + Alt + S | Shorten what you selected, without losing facts |
| Ctrl + Alt + F | Fill in the field you are in, from what is around it |
| Ctrl + Alt + Z | Put back what was there before the last action |

Nothing is destroyed. Ctrl + Alt + Z always puts the previous text back, and the app's own undo
(Ctrl + Z) does the same, because the replacement is one normal edit.

**Pausing.** **Ctrl + Alt + P** pauses everything. The same keys resume it. While paused, no card
appears and no hotkey does anything.

## Where the model comes from

There are two ways to give it a brain, and both are free and local.

**The simple one: a local model program.** Install a small program that serves a model on your
own machine, such as llama.cpp, Ollama or LM Studio, and point Clavo at it. In the notes window's
settings, set the address to the one that program prints, usually `http://127.0.0.1:8089`. Nothing
leaves your machine.

**Your own key, if you have one.** If you already pay for an AI service and have a key, Clavo can
use it instead. The key is stored encrypted on your machine and never appears in any log or
window. There is no Clavo account and no billing in between.

If neither is set up, the popup and the notes still work. Only the rewriting needs a model, and
it will tell you so in plain words instead of failing silently.

## What the messages mean

The app is deliberately quiet, but when it refuses it says why, in a short line:

- **Paused**: you pressed the pause keys earlier. Press them again.
- **Nothing selected**: the action needs text selected first. Select the words and try again.
- **A password field**: it will not read or change a password field, ever. That is on purpose.
- **A read-only field**: the text cannot be changed there.
- **An app you blocked**: some apps are on the do-not-touch list.
- **The model did not answer**: the local model program is not running, or the address is wrong.
- **The text changed while it was thinking**: you carried on typing or clicked elsewhere, so it
  threw its answer away rather than paste it in the wrong place. Try again.

## The one helper process

For apps whose text fields Windows cannot classify by itself (browsers, Electron apps), Clavo asks
the accessibility layer what has the focus. That call can crash the program that makes it, because
it runs inside the other app's code, so Clavo makes it in a small separate process (`src\MsaaProbe.ahk`,
one per window) instead of in the engine. If that probe crashes, Clavo writes one `msaa-fault` line
for that app and carries on with the popup and the actions; it simply stops offering itself in that
app. The journal says `msaa-probe` at startup with the interpreter it will use, so a build that
cannot find it says so instead of looking like an app with no text fields.

`CLAVO_MSAA_PROBE_FAULT` makes that probe fail on purpose; it exists so the automated tests can
prove Clavo survives a probe crash on every run. It only ever affects that short-lived helper
process - never the engine - and the app itself never sets it.

## What to look at when you try it on a real PC

These are the things no automated test can judge, so they are worth a few minutes:

1. Does the installer finish without a scary warning, and does the Start menu entry start Clavo
   with its engine?
2. Does the card appear next to the cursor in the apps you actually use, not just Notepad?
3. Does Ctrl + Alt + R replace the selection where you expect, and does Ctrl + Alt + Z put it
   back exactly?
4. Does the card stay out of the way of what you are typing?
5. Do the refusals read like plain English rather than error codes?
6. When you uninstall, is everything gone except your notes? Your notes are kept on purpose.
7. Open `%APPDATA%\PromptPocket\events.log` after the first launch and read the first line. You
   should see `"event":"msaa-probe"` with an `"exe"` that is an `AutoHotkey64.exe` sitting in the
   same folder Clavo was installed into (`%LOCALAPPDATA%\Programs\Clavo`), not `Clavo.exe`. That
   line names the small helper Clavo uses to ask other apps where the text field is. If it says
   `"event":"msaa-off"` instead, the reason is in the same line and Clavo still works - it just
   stops offering itself in apps whose fields Windows cannot identify by itself, such as browsers.

If something looks wrong, the app keeps a plain log of what it decided. It is a text file called
`events.log` in `%APPDATA%\PromptPocket`, and the last few lines usually say what happened.
