// Clavo popup shell.
// Frameless, non-activating, always-on-top transparent WebView2 window.
// Engine -> shell : NDJSON lines on the child engine's stdout (results/hide/theme/quit).
// Shell -> engine : WM_COPYDATA to hidden window "PromptPocketEngine" (UTF-16 JSON line).
// UI    <-> shell : chrome.webview postMessage bridge.
using System.Diagnostics;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;

namespace Clavo.Shell;

internal static class Program
{
    [STAThread]
    private static int Main(string[] args)
    {
        ApplicationConfiguration.Initialize();
        var opt = Options.Parse(args);
        Application.Run(new PopupContext(opt));
        return 0;
    }
}

internal sealed class Options
{
    public bool Demo;
    public bool SelfTestTray;
    public bool SelfTestMgr;
    public string? EnginePath;
    public string EngineArgs = "--headless";
    public string UiDir = "";
    public string LogPath = Path.Combine(Path.GetTempPath(), "Clavo", "shell-events.ndjson");

    public static Options Parse(string[] args)
    {
        var o = new Options { UiDir = DefaultUiDir() };
        for (var i = 0; i < args.Length; i++)
        {
            switch (args[i])
            {
                case "--demo": o.Demo = true; break;
                case "--engine": o.EnginePath = args[++i]; break;
                case "--engine-args": o.EngineArgs = args[++i]; break;
                case "--ui": o.UiDir = Path.GetFullPath(args[++i]); break;
                case "--log": o.LogPath = args[++i]; break;
                case "--selftest-tray": o.SelfTestTray = true; break;
                case "--selftest-mgr": o.SelfTestMgr = true; break;
            }
        }
        return o;
    }

    private static string DefaultUiDir() =>
        Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "ui"));
}

internal sealed class PopupContext : ApplicationContext
{
    private readonly Options _opt;
    private readonly PopupForm _form;
    private Process? _engine;
    private readonly object _writeLock = new();
    private NotifyIcon? _tray;
    private Icon? _trayIcon;
    private ToolStripMenuItem? _pauseItem;
    private bool _engineWindowMissLogged;
    private ManagerForm? _mgr;
    private volatile bool _pendingSave;
    private volatile bool _pendingSettings;
    private volatile string? _pendingFileOp;
    internal volatile bool EngineReady;
    private bool _paused;

    public PopupContext(Options opt)
    {
        _opt = opt;
        Directory.CreateDirectory(Path.GetDirectoryName(opt.LogPath)!);
        _form = new PopupForm(opt, this);
        // Park offscreen at 1x1 instead of hiding: WebView2 throttles rendering
        // (rAF, size events) in a hidden window, which broke CI. Offscreen keeps
        // the page fully alive while nothing shows over the user's work.
        InitTray();
        if (opt.Demo) StartDemo(); else StartEngine();
        if (opt.SelfTestTray) _ = Task.Run(SelfTestTray);
        if (opt.SelfTestMgr) _ = Task.Run(SelfTestMgr);
    }

    internal void Log(JsonElement ev)
    {
        var line = ev.GetRawText();
        lock (_writeLock)
        {
            try { Console.Out.WriteLine(line); Console.Out.Flush(); } catch { }
            File.AppendAllText(_opt.LogPath, line + "\n");
        }
    }

    // Engine says a typing/search bar was focused. In AI ghost mode, read the
    // surrounding page text via UI Automation and push it to the engine as the
    // completion context (memory only; the log records the length, never the text).
    internal void EngineFocus()
    {
        try
        {
            if (!File.Exists(SettingsPath)) return;
            using var doc = JsonDocument.Parse(File.ReadAllText(SettingsPath));
            var r = doc.RootElement;
            var ai = r.TryGetProperty("focusMode", out var fm) && fm.GetString() == "ghost"
                && r.TryGetProperty("ghostSource", out var gs) && gs.GetString() == "ai";
            if (!ai) return;
        }
        catch { return; }
        _ = Task.Run(() =>
        {
            var t = UiaContext.Read(1200);
            if (string.IsNullOrWhiteSpace(t)) return;
            try
            {
                using var d = JsonDocument.Parse(JsonSerializer.Serialize(new { cmd = "ai-context", text = t }));
                SendToEngine(d.RootElement.Clone());
                Log(JsonSerializer.SerializeToElement(new Dictionary<string, object> { ["event"] = "uia-context", ["chars"] = t.Length }));
            }
            catch { }
        });
    }

    // Tray icon with the right-click menu (Cadence's menu-bar mark equivalent).
    // Pause/Resume and Quit map to the engine's existing commands.
    private void InitTray()
    {
        var menu = new ContextMenuStrip();
        var openItem = new ToolStripMenuItem("Open Clavo", null, (_, _) => OpenManager());
        _pauseItem = new ToolStripMenuItem("Pause typing watch", null, (_, _) => TogglePause());
        var quitItem = new ToolStripMenuItem("Quit Clavo", null, (_, _) => Quit());
        menu.Items.Add(openItem);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(_pauseItem);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(quitItem);
        _trayIcon = MakeIcon();
        _tray = new NotifyIcon { Icon = _trayIcon, Text = "Clavo", ContextMenuStrip = menu, Visible = true };
    }

    private static Icon MakeIcon()
    {
        // Orange rounded square with a C, matching clavo.ico.
        var bmp = new Bitmap(32, 32);
        using (var g = System.Drawing.Graphics.FromImage(bmp))
        {
            g.Clear(Color.Transparent);
            using var brush = new SolidBrush(Color.FromArgb(196, 66, 27));
            g.FillRectangle(brush, 2, 2, 28, 28);
            using var font = new Font("Segoe UI", 17, FontStyle.Bold);
            g.DrawString("C", font, Brushes.White, 7, 3);
        }
        var icon = Icon.FromHandle(bmp.GetHicon());
        bmp.Dispose();
        return icon; // HICON destroyed via DestroyIcon on exit
    }

    private void TogglePause()
    {
        _paused = !_paused;
        using var doc = JsonDocument.Parse(_paused ? "{\"event\":\"pause\"}" : "{\"event\":\"resume\"}");
        SendToEngine(doc.RootElement.Clone());
        _pauseItem!.Text = _paused ? "Resume typing watch" : "Pause typing watch";
        Log(JsonSerializer.SerializeToElement(new Dictionary<string, object> {
            ["event"] = "tray", ["action"] = _paused ? "pause" : "resume" }));
    }

    private void Quit()
    {
        Log(JsonSerializer.SerializeToElement(new Dictionary<string, object> { ["event"] = "tray", ["action"] = "quit" }));
        try
        {
            using var doc = JsonDocument.Parse("{\"event\":\"quit\"}");
            SendToEngine(doc.RootElement.Clone());
        }
        catch { }
        Application.Exit();
    }

    // CI hook: drive the real menu handlers and log what happened, so the tray
    // menu is proven against the real engine without UI automation.
    private async Task SelfTestTray()
    {
        try { await SelfTestTrayCore(); }
        catch (Exception ex) { SelfTestFailed("tray", ex); }
    }

    private async Task SelfTestTrayCore()
    {
        var t = Environment.TickCount64;
        while (!EngineReady && Environment.TickCount64 - t < 15000) await Task.Delay(100);
        Log(JsonSerializer.SerializeToElement(new Dictionary<string, object> {
            ["event"] = "tray_selftest", ["engine_ready"] = EngineReady }));
        if (!EngineReady) { Application.Exit(); return; }
        _form.BeginInvoke((MethodInvoker)(() => _pauseItem!.PerformClick()));
        await Task.Delay(800);
        _form.BeginInvoke((MethodInvoker)(() => _pauseItem!.PerformClick()));
        await Task.Delay(800);
        _form.BeginInvoke((MethodInvoker)(() =>
        {
            Log(JsonSerializer.SerializeToElement(new Dictionary<string, object> { ["event"] = "tray_selftest", ["done"] = true }));
            Quit();
        }));
    }

    // ---- manager window (Open Clavo) ----
    // Data dir: the engine's --data argument, else the engine's default.
    internal string DataDir
    {
        get
        {
            var parts = _opt.EngineArgs.Split(' ', StringSplitOptions.RemoveEmptyEntries);
            for (var i = 0; i + 1 < parts.Length; i++)
                if (parts[i] == "--data") return parts[i + 1];
            return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "PromptPocket");
        }
    }

    internal string NotesPath => Path.Combine(DataDir, "notes.json");
    internal string SettingsPath => Path.Combine(DataDir, "settings.json");

    // The engine owns the notes store (notes.db, SQLite). The shell caches the
    // last list the engine sent and turns the manager's whole-list save into
    // add/update/delete commands. Note fields on the wire: id/title/body/tags/
    // apps; the manager keeps using "text", normalized here.
    private JsonElement _lastNotes = JsonSerializer.SerializeToElement(Array.Empty<object>());
    private int _pendingSaveOps;

    private static string? Str(JsonElement n, string prop) =>
        n.TryGetProperty(prop, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;

    private static JsonElement Arr(JsonElement n, string prop) =>
        n.TryGetProperty(prop, out var v) && v.ValueKind == JsonValueKind.Array ? v.Clone() : JsonSerializer.SerializeToElement(Array.Empty<object>());

    // The manager page sends "mgr-ready" once its script has run. The selftest waits for that
    // signal with a cap instead of sleeping a guessed four seconds on every run.
    internal TaskCompletionSource? MgrReady;

    // ---- in-place actions: say what is happening -------------------------------------------
    // A hotkey that shows nothing until the text changes reads as broken, and a refusal that is
    // only in a log file is worse. A small non-activating card next to the caret says "working",
    // then "done", then goes away, or says why it refused in plain words. It never takes focus:
    // the engine refuses to paste into a window the user has left, and the card must not be the
    // thing that moves them.
    private Toast? _toast;

    internal void ActionWorking(JsonElement ev)
    {
        var verb = Kind(ev) switch
        {
            "rewrite" => "Rewriting",
            "expand" => "Continuing",
            "shorten" => "Shortening",
            "fill" => "Filling in",
            _ => "Working"
        };
        ShowToast(verb + "\u2026", ev, 30000);
    }

    internal void ActionFinished(JsonElement ev)
    {
        var kind = ev.TryGetProperty("event", out var k) ? k.GetString() : "";
        if (kind == "action")
        {
            ShowToast("Done. Ctrl+Alt+Z puts it back.", ev, 1800);
            return;
        }
        ShowToast(PlainReason(ev), ev, 5000);
    }

    private static string Kind(JsonElement ev) =>
        ev.TryGetProperty("name", out var n) && n.ValueKind == JsonValueKind.String ? n.GetString() ?? "" : "";

    // Every refusal reason the engine can send, in words a person can act on.
    internal static string PlainReason(JsonElement ev)
    {
        var reason = ev.TryGetProperty("reason", out var r) && r.ValueKind == JsonValueKind.String ? r.GetString() : "";
        var message = ev.TryGetProperty("message", out var m) && m.ValueKind == JsonValueKind.String ? m.GetString() : "";
        return reason switch
        {
            "paused" => "Paused. Press Ctrl+Alt+P to resume.",
            "needs-selection" => "Select the text first, then try again.",
            "needs-instruction" => "Type what you want in the field first.",
            "password" => "That is a password field, so I left it alone.",
            "readonly" => "That field is read-only.",
            "excluded" => "This app is on the do-not-touch list.",
            "self" => "That is Clavo's own window.",
            "busy" => "Still working on the last one.",
            "disabled" => "In-place actions are switched off in settings.",
            "no-route" => "No model is set up yet. See docs/DEMO.md.",
            "too-long" => "That selection is too long for one request.",
            "unknown" => "That action is not one I know.",
            "" => string.IsNullOrEmpty(message) ? "It did not work, and it did not say why." : message,
            _ => string.IsNullOrEmpty(message) ? (reason ?? "") : message!
        };
    }

    private void ShowToast(string text, JsonElement ev, int ms)
    {
        var x = ev.TryGetProperty("caretX", out var mx) && mx.ValueKind == JsonValueKind.Number ? mx.GetInt32() : 0;
        var y = ev.TryGetProperty("caretY", out var my) && my.ValueKind == JsonValueKind.Number ? my.GetInt32() : 0;
        _toast ??= new Toast();
        _toast.ShowText(text, x, y, ms);
    }

    internal void RequestNotes()
    {
        SendRawToEngine("{\"cmd\":\"list-notes\"}");
    }

    internal JsonElement ReadNotes() => _lastNotes.Clone();

    internal void EngineNotes(JsonElement ev)
    {
        if (!ev.TryGetProperty("items", out var items) || items.ValueKind != JsonValueKind.Array) return;
        var norm = new List<Dictionary<string, object?>>();
        foreach (var n in items.EnumerateArray())
        {
            norm.Add(new Dictionary<string, object?>
            {
                ["id"] = Str(n, "id") ?? "",
                ["title"] = Str(n, "title") ?? "",
                ["text"] = Str(n, "body") ?? Str(n, "text") ?? "",
                ["tags"] = Arr(n, "tags"),
                ["apps"] = Arr(n, "apps"),
            });
        }
        var json = JsonSerializer.Serialize(norm);
        using var doc = JsonDocument.Parse(json);
        _lastNotes = doc.RootElement.Clone();
        _mgr?.PostNotesRaw(json);
    }

    private static bool SameNote(JsonElement a, JsonElement b) =>
        Str(a, "title") == Str(b, "title") && Str(a, "text") == Str(b, "text")
        && Arr(a, "tags").GetRawText() == Arr(b, "tags").GetRawText()
        && Arr(a, "apps").GetRawText() == Arr(b, "apps").GetRawText();

    internal void SaveNotes(JsonElement notes)
    {
        if (notes.ValueKind != JsonValueKind.Array) { _mgr?.PostSaveAck(false, "notes is not an array", null); return; }
        foreach (var n in notes.EnumerateArray())
        {
            if (n.ValueKind != JsonValueKind.Object || Str(n, "id") == null || Str(n, "text") == null)
            {
                _mgr?.PostSaveAck(false, "every note needs a string id and text", null);
                return;
            }
        }
        var oldById = new Dictionary<string, JsonElement>();
        foreach (var n in _lastNotes.EnumerateArray()) oldById[Str(n, "id")!] = n.Clone();
        var newById = new Dictionary<string, JsonElement>();
        foreach (var n in notes.EnumerateArray()) newById[Str(n, "id")!] = n.Clone();

        var ops = new List<string>();
        foreach (var kv in oldById)
            if (!newById.ContainsKey(kv.Key))
                ops.Add(JsonSerializer.Serialize(new { cmd = "delete-note", id = kv.Key }));
        foreach (var kv in newById)
        {
            if (!oldById.TryGetValue(kv.Key, out var old) || !SameNote(old, kv.Value))
                ops.Add(JsonSerializer.Serialize(new {
                    cmd = oldById.ContainsKey(kv.Key) ? "update-note" : "add-note",
                    id = kv.Key, title = Str(kv.Value, "title") ?? "", body = Str(kv.Value, "text") ?? "",
                    tags = Arr(kv.Value, "tags"), apps = Arr(kv.Value, "apps") }));
        }
        if (ops.Count == 0) { _mgr?.PostSaveAck(true, null, null); return; }
        _pendingSaveOps = ops.Count;
        _pendingSave = true;
        foreach (var op in ops) SendRawToEngine(op);
    }

    internal void EngineNoteAck(JsonElement ev)
    {
        if (!_pendingSave) return;
        var ok = ev.TryGetProperty("ok", out var k) && k.ValueKind == JsonValueKind.Number && k.GetInt32() == 1;
        if (!ok)
        {
            _pendingSave = false;
            _pendingSaveOps = 0;
            var msg = ev.TryGetProperty("error", out var m) ? m.GetString() : "engine rejected a change";
            _mgr?.PostSaveAck(false, msg, null);
            Log(JsonSerializer.SerializeToElement(new Dictionary<string, object> { ["event"] = "manager", ["action"] = "save_failed" }));
            return;
        }
        _pendingSaveOps--;
        if (_pendingSaveOps <= 0)
        {
            _pendingSave = false;
            _mgr?.PostSaveAck(true, null, null);
            Log(JsonSerializer.SerializeToElement(new Dictionary<string, object> { ["event"] = "manager", ["action"] = "saved" }));
        }
    }

    // Mirrors the engine's known settings keys and types (src/Settings.ahk).
    // Unknown keys are ignored, exactly as the engine ignores them. logFile and
    // headless are plumbing for tests and the bridge and are not editable here.
    internal JsonElement ReadSettings()
    {
        try
        {
            if (File.Exists(SettingsPath))
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(SettingsPath));
                if (doc.RootElement.ValueKind == JsonValueKind.Object) return doc.RootElement.Clone();
            }
        }
        catch (Exception ex) { Log(JsonSerializer.SerializeToElement(new Dictionary<string, string> { ["event"] = "shell_error", ["detail"] = "read settings: " + ex.Message })); }
        return JsonSerializer.SerializeToElement(new Dictionary<string, object?>());
    }

    internal void SaveSettings(JsonElement incoming)
    {
        if (incoming.ValueKind != JsonValueKind.Object) { _mgr?.PostSettingsAck(false, "settings must be an object"); return; }
        var validated = new Dictionary<string, JsonElement>();
        foreach (var p in incoming.EnumerateObject())
        {
            var ok = p.Name switch
            {
                "minChars" => p.Value.ValueKind == JsonValueKind.Number && p.Value.TryGetInt32(out var v) && v >= 1,
                "maxResults" => p.Value.ValueKind == JsonValueKind.Number && p.Value.TryGetInt32(out var v) && v >= 1 && v <= 10,
                "clipboardRestoreMs" => p.Value.ValueKind == JsonValueKind.Number && p.Value.TryGetInt32(out var v) && v >= 0,
                "skipPasswordFields" => p.Value.ValueKind == JsonValueKind.Number && p.Value.TryGetInt32(out var v) && (v == 0 || v == 1),
                "triggerMode" => p.Value.ValueKind == JsonValueKind.String && (p.Value.GetString() == "always" || p.Value.GetString() == "prefix"),
                "focusMode" => p.Value.ValueKind == JsonValueKind.String && (p.Value.GetString() == "off" || p.Value.GetString() == "popup" || p.Value.GetString() == "ghost"),
                "ghostSource" => p.Value.ValueKind == JsonValueKind.String && (p.Value.GetString() == "notes" || p.Value.GetString() == "ai"),
                "aiEndpoint" => p.Value.ValueKind == JsonValueKind.String && (p.Value.GetString() ?? "").StartsWith("http://127.0.0.1"),
                "aiMaxWords" => p.Value.ValueKind == JsonValueKind.Number && p.Value.TryGetInt32(out var v) && v >= 3 && v <= 40,
                "aiDebounceMs" => p.Value.ValueKind == JsonValueKind.Number && p.Value.TryGetInt32(out var v) && v >= 100 && v <= 5000,
                "aiTimeoutMs" => p.Value.ValueKind == JsonValueKind.Number && p.Value.TryGetInt32(out var v) && v >= 1000 && v <= 30000,
                "aiContextChars" => p.Value.ValueKind == JsonValueKind.Number && p.Value.TryGetInt32(out var v) && v >= 0 && v <= 8000,
                "theme" => p.Value.ValueKind == JsonValueKind.String && (p.Value.GetString() == "auto" || p.Value.GetString() == "light" || p.Value.GetString() == "dark"),
                "triggerPrefix" or "pauseHotkey" => p.Value.ValueKind == JsonValueKind.String,
                "excludeApps" => p.Value.ValueKind == JsonValueKind.Array && p.Value.EnumerateArray().All(a => a.ValueKind == JsonValueKind.String),
                _ => true, // unknown key: ignored below, as the engine would
            };
            bool known = p.Name is "minChars" or "maxResults" or "clipboardRestoreMs" or "skipPasswordFields"
                or "triggerMode" or "focusMode" or "ghostSource" or "aiEndpoint" or "aiMaxWords" or "aiDebounceMs"
                or "aiTimeoutMs" or "aiContextChars" or "theme" or "triggerPrefix" or "pauseHotkey" or "excludeApps";
            if (known && !ok) { _mgr?.PostSettingsAck(false, "bad value for " + p.Name); return; }
            if (known) validated[p.Name] = p.Value.Clone();
        }
        try
        {
            Directory.CreateDirectory(DataDir);
            var merged = new Dictionary<string, JsonElement>();
            if (File.Exists(SettingsPath))
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(SettingsPath));
                if (doc.RootElement.ValueKind == JsonValueKind.Object)
                    foreach (var p in doc.RootElement.EnumerateObject()) merged[p.Name] = p.Value.Clone();
            }
            foreach (var kv in validated) merged[kv.Key] = kv.Value;
            var tmp = SettingsPath + ".tmp";
            File.WriteAllText(tmp, JsonSerializer.Serialize(merged), new UTF8Encoding(false));
            File.Move(tmp, SettingsPath, true);
        }
        catch (Exception ex)
        {
            _mgr?.PostSettingsAck(false, "write failed: " + ex.Message);
            return;
        }
        // The engine re-reads settings.json and applies the runtime keys now
        // (reload-settings); the ack arrives as its settings-reloaded event.
        _pendingSettings = true;
        using var doc2 = JsonDocument.Parse("{\"event\":\"reload-settings\"}");
        SendToEngine(doc2.RootElement.Clone());
        Log(JsonSerializer.SerializeToElement(new Dictionary<string, object> { ["event"] = "manager", ["action"] = "settings_written" }));
    }

    internal void EngineSettingsAck(string kind, JsonElement ev)
    {
        if (!_pendingSettings) return;
        _pendingSettings = false;
        if (kind == "settings-reloaded")
        {
            _mgr?.PostSettingsAck(true, null);
            Log(JsonSerializer.SerializeToElement(new Dictionary<string, object> { ["event"] = "manager", ["action"] = "settings_saved" }));
        }
        else
        {
            var msg = ev.TryGetProperty("message", out var m) ? m.GetString() : "engine error";
            _mgr?.PostSettingsAck(false, msg);
            Log(JsonSerializer.SerializeToElement(new Dictionary<string, object> { ["event"] = "manager", ["action"] = "settings_failed" }));
        }
    }

    // Export/import run through the engine (it owns the store); the ack is its
    // file-ack event: op export {ok,count} / op import {ok,added,skipped}.
    internal void ExportNotes(string path)
    {
        _pendingFileOp = "export";
        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(new { @event = "export-notes", path }));
        SendToEngine(doc.RootElement.Clone());
    }

    internal void ImportNotes(string path)
    {
        _pendingFileOp = "import";
        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(new { @event = "import-notes", path }));
        SendToEngine(doc.RootElement.Clone());
    }

    internal void EngineFileAck(JsonElement ev)
    {
        var op = ev.TryGetProperty("op", out var o) ? o.GetString() ?? "" : "";
        var ok = ev.TryGetProperty("ok", out var k) && k.ValueKind == JsonValueKind.Number && k.GetInt32() == 1;
        int? count = ev.TryGetProperty("count", out var c) && c.ValueKind == JsonValueKind.Number ? c.GetInt32() : null;
        int? added = ev.TryGetProperty("added", out var a) && a.ValueKind == JsonValueKind.Number ? a.GetInt32() : null;
        int? skipped = ev.TryGetProperty("skipped", out var s) && s.ValueKind == JsonValueKind.Number ? s.GetInt32() : null;
        var error = ev.TryGetProperty("error", out var e) ? e.GetString() : null;
        _pendingFileOp = null;
        _mgr?.PostFileAck(op, ok, count, added, skipped, error);
        if (op == "import" && ok) _mgr?.PostNotes();
        Log(JsonSerializer.SerializeToElement(new Dictionary<string, object?> {
            ["event"] = "manager", ["action"] = op == "import" ? "imported" : "exported",
            ["ok"] = ok, ["count"] = count, ["added"] = added, ["skipped"] = skipped }));
    }

    internal void OpenManager()
    {
        if (_mgr == null || _mgr.IsDisposed) _mgr = new ManagerForm(_opt, this);
        _mgr.Show();
        _mgr.Activate();
        Log(JsonSerializer.SerializeToElement(new Dictionary<string, string> { ["event"] = "manager", ["action"] = "open" }));
    }

    internal void ManagerClosed() { _mgr = null; }

    // CI: re-navigate the manager to a specific tab (manager.html#help etc.)
    // so captured frames prove that section renders.
    internal void ManagerNavigate(string fragment) => _mgr?.NavigateTo(fragment);

    // An exception inside a selftest task used to vanish: Task.Run drops it, so the run hung
    // until the step's timeout with no line and no exit code. Both selftests go through here.
    private void SelfTestFailed(string which, Exception ex)
    {
        try
        {
            Log(JsonSerializer.SerializeToElement(new Dictionary<string, object> {
                ["event"] = "selftest_error", ["selftest"] = which, ["error"] = ex.ToString() }));
        }
        catch { }
        try { Environment.Exit(3); } catch { }
    }

    private async Task SelfTestMgr()
    {
        try { await SelfTestMgrCore(); }
        catch (Exception ex) { SelfTestFailed("mgr", ex); }
    }

    private async Task SelfTestMgrCore()
    {
        var t = Environment.TickCount64;
        while (!EngineReady && Environment.TickCount64 - t < 15000) await Task.Delay(100);
        if (!EngineReady)
        {
            Log(JsonSerializer.SerializeToElement(new Dictionary<string, object> { ["event"] = "mgr_selftest", ["engine_ready"] = false }));
            Application.Exit();
            return;
        }
        MgrReady = new TaskCompletionSource();
        var opened = new TaskCompletionSource();
        _form.BeginInvoke((MethodInvoker)(() => { OpenManager(); opened.SetResult(); }));
        await opened.Task;
        // The page reports "mgr-ready" when its script has run. Wait for that, keeping the old
        // four seconds only as the cap for a page that never reports: as a fixed sleep it cost
        // every run four seconds it did not need.
        await Task.WhenAny(MgrReady.Task, Task.Delay(4000));
        // SaveNotes runs on the UI thread; wait for it to finish (it sets
        // _pendingSave) before polling for the engine's reload ack, otherwise
        // the loop below sees _pendingSave==false and exits before the save
        // even starts.
        var saved = new TaskCompletionSource();
        _form.BeginInvoke((MethodInvoker)(() =>
        {
            var notes = ReadNotes();
            var list = notes.ValueKind == JsonValueKind.Array
                ? notes.EnumerateArray().Select(n => n.Clone()).ToList()
                : new System.Collections.Generic.List<JsonElement>();
            list.RemoveAll(n => n.TryGetProperty("id", out var i) && i.GetString() == "ci-selftest");
            using var extra = JsonDocument.Parse("{\"id\":\"ci-selftest\",\"title\":\"CI selftest note\",\"text\":\"pasted by the ci selftest\",\"tags\":[\"ci\"],\"apps\":[]}");
            list.Add(extra.RootElement.Clone());
            SaveNotes(JsonSerializer.SerializeToElement(list));
            saved.SetResult();
        }));
        await saved.Task;
        t = Environment.TickCount64;
        while (_pendingSave && Environment.TickCount64 - t < 12000) await Task.Delay(100);
        var ok = !_pendingSave; // note-ack(s) received ok from the engine store
        // Exercise the settings save path too (S4): set maxResults to 7 and
        // confirm it lands in settings.json alongside the untouched logFile key.
        var settingsDone = new TaskCompletionSource();
        _form.BeginInvoke((MethodInvoker)(() =>
        {
            using var doc = JsonDocument.Parse("{\"maxResults\":7}");
            SaveSettings(doc.RootElement.Clone());
            settingsDone.SetResult();
        }));
        await settingsDone.Task;
        t = Environment.TickCount64;
        while (_pendingSettings && Environment.TickCount64 - t < 12000) await Task.Delay(100);
        var settingsOk = false;
        try { settingsOk = !_pendingSettings && File.Exists(SettingsPath) && File.ReadAllText(SettingsPath).Contains("\"maxResults\":7"); } catch { }
        // Exercise the engine's export-notes/import-notes round trip.
        var exportPath = Path.Combine(DataDir, "ci-export.json");
        var opDone = new TaskCompletionSource();
        _form.BeginInvoke((MethodInvoker)(() => { ExportNotes(exportPath); opDone.SetResult(); }));
        await opDone.Task;
        t = Environment.TickCount64;
        while (_pendingFileOp != null && Environment.TickCount64 - t < 12000) await Task.Delay(100);
        var exportOk = false;
        try { exportOk = _pendingFileOp == null && File.Exists(exportPath) && File.ReadAllText(exportPath).Contains("ci-selftest"); } catch { }
        opDone = new TaskCompletionSource();
        _form.BeginInvoke((MethodInvoker)(() => { ImportNotes(exportPath); opDone.SetResult(); }));
        await opDone.Task;
        t = Environment.TickCount64;
        while (_pendingFileOp != null && Environment.TickCount64 - t < 12000) await Task.Delay(100);
        var importOk = _pendingFileOp == null; // same ids: all skipped, ack ok
        Log(JsonSerializer.SerializeToElement(new Dictionary<string, object> { ["event"] = "mgr_selftest", ["opened"] = true, ["saved"] = ok, ["settings"] = settingsOk, ["export"] = exportOk, ["import"] = importOk }));
        // Show the Help tab before quitting so the captured frames prove it renders.
        _form.BeginInvoke((MethodInvoker)(() => ManagerNavigate("#help")));
        await Task.Delay(1200);
        await Task.Delay(500);
        _form.BeginInvoke((MethodInvoker)(() => Quit()));
    }

    private void StartEngine()
    {
        var path = _opt.EnginePath ?? Path.Combine(AppContext.BaseDirectory, "PromptPocketEngine.exe");
        if (!File.Exists(path))
        {
            Log(JsonSerializer.SerializeToElement(new Dictionary<string, string> { ["event"] = "shell_error", ["detail"] = "engine not found: " + path }));
            ExitThread();
            return;
        }
        _engine = new Process
        {
            StartInfo = new ProcessStartInfo(path, _opt.EngineArgs)
            {
                RedirectStandardOutput = true,
                UseShellExecute = false,
                CreateNoWindow = true,
                StandardOutputEncoding = Encoding.UTF8
            },
            EnableRaisingEvents = true
        };
        _engine.Exited += (_, _) => _form.BeginInvoke((MethodInvoker)(() => ExitThread()));
        _engine.Start();
        _ = Task.Run(async () =>
        {
            // If this loop dies, the engine's stdout pipe stops draining and the engine blocks on
            // its next write with no line anywhere to say why. A dead reader has to say so.
            try
            {
                string? line;
                while ((line = await _engine.StandardOutput.ReadLineAsync()) != null)
                {
                    // Copy before BeginInvoke: the closure captures the variable,
                    // not the value - without the copy a fast second line
                    // overwrites the first before the UI thread runs it.
                    var l = line;
                    _form.BeginInvoke((MethodInvoker)(() => _form.HandleEngineLine(l)));
                }
                Log(JsonSerializer.SerializeToElement(new Dictionary<string, string> {
                    ["event"] = "shell_error", ["detail"] = "engine stdout closed" }));
            }
            catch (Exception ex)
            {
                try
                {
                    Log(JsonSerializer.SerializeToElement(new Dictionary<string, string> {
                        ["event"] = "shell_error", ["detail"] = "engine stdout reader stopped: " + ex.Message }));
                }
                catch { }
            }
        });
    }

    internal void SendToEngine(JsonElement ev)
    {
        // Engine contract: UI-originated messages arrive as {"cmd": ...}.
        var kind = ev.GetProperty("event").GetString();
        var payload = kind switch
        {
            "ready" => "{\"cmd\":\"ready\"}",
            "pick" => JsonSerializer.Serialize(new { cmd = "pick", id = ev.GetProperty("id").GetString() }),
            "nav" => "{\"cmd\":\"nav\",\"index\":" + ev.GetProperty("index").GetInt32() + "}",
            "close" => "{\"cmd\":\"close\"}",
            "reload" => "{\"cmd\":\"reload\"}",
            "reload-settings" => "{\"cmd\":\"reload-settings\"}",
            "list-notes" => "{\"cmd\":\"list-notes\"}",
            "export-notes" => JsonSerializer.Serialize(new { cmd = "export-notes", path = ev.GetProperty("path").GetString() }),
            "import-notes" => JsonSerializer.Serialize(new { cmd = "import-notes", path = ev.GetProperty("path").GetString() }),
            "pause" => "{\"cmd\":\"pause\"}",
            "resume" => "{\"cmd\":\"resume\"}",
            "quit" => "{\"cmd\":\"quit\"}",
            _ => ev.GetRawText()
        };
        SendRawToEngine(payload);
    }

    // WM_COPYDATA to the engine's hidden window. There is no file fallback:
    // the engine reads only WM_COPYDATA, so a missing window means the
    // command is dropped; log it once so real-PC debugging can see it.
    internal void SendRawToEngine(string payload)
    {
        var hwnd = NativeMethods.FindWindow(null, "PromptPocketEngine");
        if (hwnd == IntPtr.Zero)
        {
            if (!_engineWindowMissLogged)
            {
                _engineWindowMissLogged = true;
                Log(JsonSerializer.SerializeToElement(new Dictionary<string, string> {
                    ["event"] = "shell_error", ["detail"] = "engine window not found; command dropped: " + payload }));
            }
            return;
        }
        var bytes = (payload.Length + 1) * 2;
        var ptr = Marshal.StringToHGlobalUni(payload);
        try
        {
            var cds = new NativeMethods.COPYDATASTRUCT { dwData = IntPtr.Zero, cbData = bytes, lpData = ptr };
            NativeMethods.SendMessage(hwnd, NativeMethods.WM_COPYDATA, _form.Handle, ref cds);
        }
        finally { Marshal.FreeHGlobal(ptr); }
    }

    // Keep the tray menu in sync when the engine is paused by its own hotkey.
    internal void SetPaused(bool paused)
    {
        _paused = paused;
        if (_pauseItem != null) _pauseItem.Text = paused ? "Resume typing watch" : "Pause typing watch";
    }

    protected override void OnMainFormClosed(object? sender, EventArgs e)
    {
        try { if (_engine is { HasExited: false }) _engine.Kill(); } catch { }
        try { if (_tray != null) { _tray.Visible = false; _tray.Dispose(); } } catch { }
        try { if (_trayIcon != null) { NativeMethods.DestroyIcon(_trayIcon.Handle); _trayIcon.Dispose(); } } catch { }
        base.OnMainFormClosed(sender, e);
    }

    // ---- demo: scripted engine session so CI can screenshot a real run ----
    private void StartDemo()
    {
        var itemsAll = new[]
        {
            new { id = "s1", title = "git amend last commit", body = "git commit --amend --no-edit", tags = new[] { "git", "shell" }, apps = new[] { "WindowsTerminal", "Code" }, score = 0.98 },
            new { id = "s2", title = "GitHub PR reply - change request", body = "Thanks for the PR. Two changes before merge: ...", tags = new[] { "github", "reply" }, apps = new[] { "chrome" }, score = 0.91 },
            new { id = "s3", title = "Meeting notes template", body = "Attendees: / Decisions: / Actions:", tags = new[] { "notes" }, apps = Array.Empty<string>(), score = 0.87 },
            new { id = "s4", title = "https://lakshandevlang.pages.dev/addons/palettes/", body = "DevLang palettes page", tags = new[] { "link", "design" }, apps = new[] { "chrome" }, score = 0.84 },
            new { id = "s5", title = "Image gen prompt - product shot", body = "Studio product photo, soft key light, warm white backdrop...", tags = new[] { "prompt", "image" }, apps = Array.Empty<string>(), score = 0.81 }
        };
        var itemsGit = new[] { itemsAll[0], itemsAll[1] };
        var seq = new (int ms, string json)[]
        {
            (1500, JsonSerializer.Serialize(new { @event = "results", query = "", selected = 1, x = 120, y = 140, items = itemsAll })),
            (6000, JsonSerializer.Serialize(new { @event = "results", query = "git", selected = 1, x = 120, y = 140, items = itemsGit })),
            (8000, JsonSerializer.Serialize(new { @event = "results", query = "git", selected = 2, x = 120, y = 140, items = itemsGit })),
            (9500, JsonSerializer.Serialize(new { @event = "hide" })),
            (11000, JsonSerializer.Serialize(new { @event = "quit" }))
        };
        var t = new System.Windows.Forms.Timer { Interval = 100 };
        var started = Environment.TickCount;
        var next = 0;
        t.Tick += (_, _) =>
        {
            while (next < seq.Length && Environment.TickCount - started >= seq[next].ms)
            {
                _form.HandleEngineLine(seq[next].json);
                next++;
            }
            if (next >= seq.Length) { t.Stop(); }
        };
        t.Start();
    }
}

internal sealed class PopupForm : Form
{
    private const int WS_EX_TOOLWINDOW = 0x00000080;
    private const int WS_EX_TOPMOST = 0x00000008;
    private const int WS_EX_NOACTIVATE = 0x08000000;

    private readonly Options _opt;
    private readonly PopupContext _ctx;
    private CoreWebView2Controller? _ctl;
    private bool _coreReady;
    private bool _parked;
    private string? _lastResults;   // latest results payload, replayed when the UI reports ready
    private Rectangle _cardRect;      // card bounds inside the window, physical px
    private int _cardRadius;
    private bool _hasRegion;
    private readonly System.Collections.Generic.List<string> _pending = new();
    private Size _contentSize = new(600, 220);

    public PopupForm(Options opt, PopupContext ctx)
    {
        _opt = opt; _ctx = ctx;
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = FormStartPosition.Manual;
        TopMost = true;
        _parked = true;
        BackColor = Color.Magenta;          // punched out by TransparencyKey
        TransparencyKey = Color.Magenta;
        Location = new Point(-32000, -32000);
        Size = new Size(8, 8);
        Show();   // visible but parked offscreen; the form was never shown after the park change
        _ = InitAsync();
    }

    protected override CreateParams CreateParams
    {
        get
        {
            var cp = base.CreateParams;
            cp.ExStyle |= WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE;
            return cp;
        }
    }
    protected override bool ShowWithoutActivation => true;

    private async Task InitAsync()
    {
        var env = await CoreWebView2Environment.CreateAsync();
        _ctl = await env.CreateCoreWebView2ControllerAsync(Handle);
        _ctl.DefaultBackgroundColor = Color.Transparent;
        _ctl.Bounds = ClientRectangle;
        var core = _ctl.CoreWebView2;
        core.SetVirtualHostNameToFolderMapping("promptpocket.local", _opt.UiDir,
            CoreWebView2HostResourceAccessKind.Allow);
        core.WebMessageReceived += (_, e) =>
        {
            JsonDocument doc;
            try { doc = JsonDocument.Parse(e.WebMessageAsJson); } catch { return; }
            using (doc)
            {
            var ev = doc.RootElement;
            if (!ev.TryGetProperty("event", out var kindEl)) return;
            var kind = kindEl.GetString();
            _ctx.Log(ev.Clone());
            if (kind == "ready" && _lastResults != null)
            {
                // UI finished loading: replay results that arrived before it could listen
                _ctl?.CoreWebView2?.PostWebMessageAsJson(_lastResults);
            }
            if (kind == "open-manager")
            {
                _ctx.OpenManager();
            }
            else if (kind == "size" && ev.TryGetProperty("w", out var w) && ev.TryGetProperty("h", out var h))
            {
                _contentSize = new Size(w.GetInt32(), h.GetInt32());
                if (ev.TryGetProperty("cw", out var cw) && ev.TryGetProperty("ch", out var ch))
                {
                    _cardRect = new Rectangle(
                        ev.TryGetProperty("cx", out var cx) ? cx.GetInt32() : 0,
                        ev.TryGetProperty("cy", out var cy) ? cy.GetInt32() : 0,
                        cw.GetInt32(), ch.GetInt32());
                    _cardRadius = ev.TryGetProperty("r", out var r) ? r.GetInt32() : 24;
                    _hasRegion = true;
                }
                Size = _contentSize;
                ApplyRegion();
            }
            else
            {
                _ctx.SendToEngine(ev.Clone());
            }
            }
        };
        core.Navigate("https://promptpocket.local/index.html");
        _coreReady = true;
        lock (_pending)
        {
            foreach (var line in _pending) HandleEngineLine(line);
            _pending.Clear();
        }
    }

    internal void HandleEngineLine(string line)
    {
        if (string.IsNullOrWhiteSpace(line)) return;
        if (!_coreReady) { lock (_pending) { _pending.Add(line); } return; }
        JsonDocument doc;
        try { doc = JsonDocument.Parse(line); } catch { return; }
        using (doc)
        {
            var ev = doc.RootElement;
            if (!ev.TryGetProperty("event", out var kindEl)) return;
            var kind = kindEl.GetString();
            _ctx.Log(JsonSerializer.SerializeToElement(new Dictionary<string, object> {
                ["event"] = "engine_event", ["kind"] = kind ?? "", ["t"] = Environment.TickCount64 }));
            switch (kind)
            {
                case "results":
                    Size = _contentSize;
                    if (ev.TryGetProperty("x", out var x) && ev.TryGetProperty("y", out var y))
                        Location = PlaceNearCaret(new Point(x.GetInt32(), y.GetInt32()));
                    _parked = false;
                    _ctx.Log(JsonSerializer.SerializeToElement(new Dictionary<string, object> {
                        ["event"] = "placed", ["visible"] = Visible, ["t"] = Environment.TickCount64, ["x"] = Location.X, ["y"] = Location.Y,
                        ["w"] = Size.Width, ["h"] = Size.Height,
                        ["caret_x"] = ev.TryGetProperty("x", out var cx) ? cx.GetInt32() : -1,
                        ["caret_y"] = ev.TryGetProperty("y", out var cy) ? cy.GetInt32() : -1 }));
                    _lastResults = ev.GetRawText();
                    Forward(ev);
                    break;
                case "caret":
                    // The app moved its caret after the keystroke; follow it.
                    // Items and selection are unchanged, nothing to forward.
                    if (!_parked && ev.TryGetProperty("caretX", out var mx) && ev.TryGetProperty("caretY", out var my))
                    {
                        Location = PlaceNearCaret(new Point(mx.GetInt32(), my.GetInt32()));
                        _ctx.Log(JsonSerializer.SerializeToElement(new Dictionary<string, object> {
                            ["event"] = "moved", ["x"] = Location.X, ["y"] = Location.Y,
                            ["w"] = Size.Width, ["h"] = Size.Height,
                            ["caret_x"] = mx.GetInt32(), ["caret_y"] = my.GetInt32() }));
                    }
                    break;
                case "hide":
                    _lastResults = null;
                    _parked = true;
                    Location = new Point(-32000, -32000);
                    Forward(ev);
                    break;
                case "ready": _ctx.EngineReady = true; break;
                case "action-request": _ctx.ActionWorking(ev); break;
                case "action": _ctx.ActionFinished(ev); break;
                case "action-error": _ctx.ActionFinished(ev); break;
                case "action-refused": _ctx.ActionFinished(ev); break;
                case "focus": _ctx.EngineFocus(); break;
                case "paused": _ctx.SetPaused(true); break;
                case "resumed": _ctx.SetPaused(false); break;
                case "reloaded": break; // informational (notes count after settings reload)
                case "notes": _ctx.EngineNotes(ev); break;
                case "note-ack": _ctx.EngineNoteAck(ev); break;
                case "settings-reloaded": _ctx.EngineSettingsAck("settings-reloaded", ev); break;
                case "file-ack": _ctx.EngineFileAck(ev); break;
                case "error": _ctx.EngineSettingsAck("error", ev); break;
                case "theme": Forward(ev); break;
                case "quit": Application.Exit(); break;
            }
        }
    }

    // Popup placement: x,y is the caret's bottom-left (physical px). The card stays next to the
    // caret: below it when there is room, above it when the room is only there. When it fits
    // neither - a tall card with the caret near the bottom of the screen - it takes the side with
    // more room and is allowed to run past that edge of the working area. Clamping it to the top
    // of the screen instead put it 337 px from the caret, over the line being typed: a placement
    // that is not next to the caret is worse than one that is a few pixels off the screen.
    // In every case the card's top is the caret line, or its bottom is just above it, so a check
    // can say where it belongs without knowing which side was chosen.
    private Point PlaceNearCaret(Point caret)
    {
        var wa = Screen.FromPoint(caret).WorkingArea;
        var w = _contentSize.Width;
        var h = _contentSize.Height;
        var px = Math.Min(Math.Max(caret.X, wa.Left + 4), Math.Max(wa.Left + 4, wa.Right - w - 4));
        var roomBelow = (wa.Bottom - 4) - caret.Y;
        var roomAbove = caret.Y - 28 - (wa.Top + 4);
        var py = caret.Y;                                   // below the line
        if (h > roomBelow && (h <= roomAbove || roomAbove > roomBelow))
            py = caret.Y - h - 28;                          // above it, with the gap
        return new Point(px, py);
    }

    // Clip the window to the card with a rounded region. The TransparencyKey
    // color key did not punch out on the runner (black rectangle), while a
    // window region works on any compositor.
    private void ApplyRegion()
    {
        if (!_hasRegion) return;
        var x = _cardRect.X; var y = _cardRect.Y; var w = _cardRect.Width; var h = _cardRect.Height;
        if (w < 8 || h < 8 || ClientSize.Width < x + w || ClientSize.Height < y + h) return;
        IntPtr rgn = NativeMethods.CreateRoundRectRgn(x, y, x + w + 1, y + h + 1, 2 * _cardRadius, 2 * _cardRadius);
        NativeMethods.SetWindowRgn(Handle, rgn, true); // the system owns the region after this call
    }

    protected override void OnResize(EventArgs e)
    {
        base.OnResize(e);
        if (_ctl != null) _ctl.Bounds = ClientRectangle;
        ApplyRegion();
    }

    private void Forward(JsonElement ev) =>
        _ctl?.CoreWebView2?.PostWebMessageAsJson(ev.GetRawText());
}

// The "Open Clavo" window: a normal window (not topmost, closable) hosting
// ui/manager.html. Lists, adds, edits and deletes notes; the shell owns the
// file and the engine reload.
// A small card next to the caret: "Rewriting...", "Done", or why it refused. Never activates, so
// it cannot be the reason the engine thinks the user left the field.
internal sealed class Toast : Form
{
    private readonly Label _label;
    private readonly System.Windows.Forms.Timer _hide = new();

    public Toast()
    {
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        ShowInTaskbar = false;
        TopMost = true;
        BackColor = Color.FromArgb(32, 34, 37);
        _label = new Label
        {
            AutoSize = true,
            ForeColor = Color.FromArgb(230, 232, 235),
            Font = new Font("Segoe UI", 9f),
            Padding = new Padding(10, 6, 10, 6)
        };
        Controls.Add(_label);
        _hide.Tick += (_, _) => { _hide.Stop(); Hide(); };
    }

    protected override bool ShowWithoutActivation => true;

    protected override CreateParams CreateParams
    {
        get
        {
            var cp = base.CreateParams;
            cp.ExStyle |= 0x08000000;   // WS_EX_NOACTIVATE
            return cp;
        }
    }

    public void ShowText(string text, int x, int y, int ms)
    {
        _label.Text = text;
        var size = _label.PreferredSize;
        Size = new Size(size.Width + 20, size.Height + 12);
        var screen = Screen.FromPoint(new Point(Math.Max(0, x), Math.Max(0, y))).WorkingArea;
        var left = Math.Min(Math.Max(screen.Left, x), screen.Right - Width);
        var top = Math.Min(Math.Max(screen.Top, y + 8), screen.Bottom - Height);
        Location = new Point(left, top);
        Show();
        _hide.Stop();
        _hide.Interval = Math.Max(600, ms);
        _hide.Start();
    }
}

internal sealed class ManagerForm : Form
{
    private readonly Options _opt;
    private readonly PopupContext _ctx;
    private CoreWebView2Controller? _ctl;

    public ManagerForm(Options opt, PopupContext ctx)
    {
        _opt = opt; _ctx = ctx;
        Text = "Clavo";
        StartPosition = FormStartPosition.CenterScreen;
        Size = new Size(880, 620);
        MinimumSize = new Size(640, 400);
        _ = InitAsync();
    }

    private async Task InitAsync()
    {
        var env = await CoreWebView2Environment.CreateAsync();
        _ctl = await env.CreateCoreWebView2ControllerAsync(Handle);
        _ctl.Bounds = ClientRectangle;
        var core = _ctl.CoreWebView2;
        core.SetVirtualHostNameToFolderMapping("clavo.local", _opt.UiDir,
            CoreWebView2HostResourceAccessKind.Allow);
        core.WebMessageReceived += (_, e) =>
        {
            JsonDocument doc;
            try { doc = JsonDocument.Parse(e.WebMessageAsJson); } catch { return; }
            using (doc)
            {
                var ev = doc.RootElement;
                if (!ev.TryGetProperty("event", out var kindEl)) return;
                switch (kindEl.GetString())
                {
                    case "mgr-ready": _ctx.MgrReady?.TrySetResult(); PostNotes(); PostSettings(); break;
                    case "mgr-save":
                        if (ev.TryGetProperty("notes", out var n)) _ctx.SaveNotes(n.Clone());
                        break;
                    case "mgr-save-settings":
                        if (ev.TryGetProperty("settings", out var st)) _ctx.SaveSettings(st.Clone());
                        break;
                    case "mgr-export": ExportWithDialog(); break;
                    case "mgr-import": ImportWithDialog(); break;
                }
            }
        };
        core.Navigate("https://clavo.local/manager.html");
    }

    internal void NavigateTo(string fragment)
    {
        // A fragment-only change is a same-document navigation and would not
        // re-run the page's initial-tab script, so bust it with a query.
        _ctl?.CoreWebView2?.Navigate("https://clavo.local/manager.html?r=" + Environment.TickCount64 + fragment);
    }

    internal void PostNotes() => _ctx.RequestNotes();

    internal void PostNotesRaw(string itemsJson)
    {
        _ctl?.CoreWebView2?.PostWebMessageAsJson("{\"event\":\"notes\",\"items\":" + itemsJson + "}");
    }

    private void ExportWithDialog()
    {
        using var dlg = new SaveFileDialog { Filter = "JSON files (*.json)|*.json", FileName = "clavo-notes.json", Title = "Export notes" };
        if (dlg.ShowDialog(this) == DialogResult.OK) _ctx.ExportNotes(dlg.FileName);
    }

    private void ImportWithDialog()
    {
        using var dlg = new OpenFileDialog { Filter = "JSON files (*.json)|*.json", Title = "Import notes" };
        if (dlg.ShowDialog(this) == DialogResult.OK) _ctx.ImportNotes(dlg.FileName);
    }

    internal void PostFileAck(string op, bool ok, int? count, int? added, int? skipped, string? error)
    {
        var payload = "{\"event\":\"file-ack\",\"op\":" + JsonSerializer.Serialize(op) + ",\"ok\":" + (ok ? "true" : "false")
            + (count != null ? ",\"count\":" + count : "")
            + (added != null ? ",\"added\":" + added : "")
            + (skipped != null ? ",\"skipped\":" + skipped : "")
            + (error != null ? ",\"message\":" + JsonSerializer.Serialize(error) : "") + "}";
        _ctl?.CoreWebView2?.PostWebMessageAsJson(payload);
    }

    private void PostSettings()
    {
        var s = _ctx.ReadSettings();
        _ctl?.CoreWebView2?.PostWebMessageAsJson("{\"event\":\"settings\",\"values\":" + s.GetRawText() + "}");
    }

    internal void PostSettingsAck(bool ok, string? message)
    {
        var payload = "{\"event\":\"settings-ack\",\"ok\":" + (ok ? "true" : "false")
            + (message != null ? ",\"message\":" + JsonSerializer.Serialize(message) : "") + "}";
        _ctl?.CoreWebView2?.PostWebMessageAsJson(payload);
    }

    internal void PostSaveAck(bool ok, string? message, int? count)
    {
        var payload = "{\"event\":\"save-ack\",\"ok\":" + (ok ? "true" : "false")
            + (message != null ? ",\"message\":" + JsonSerializer.Serialize(message) : "")
            + (count != null ? ",\"notes\":" + count : "") + "}";
        _ctl?.CoreWebView2?.PostWebMessageAsJson(payload);
        // Refresh the list after a successful save so the change is visible at once.
        if (ok) PostNotes();
    }

    protected override void OnResize(EventArgs e)
    {
        base.OnResize(e);
        if (_ctl != null) _ctl.Bounds = ClientRectangle;
    }

    protected override void OnFormClosed(FormClosedEventArgs e)
    {
        _ctx.ManagerClosed();
        base.OnFormClosed(e);
    }
}

internal static class NativeMethods
{
    public const uint WM_COPYDATA = 0x004A;

    [StructLayout(LayoutKind.Sequential)]
    public struct COPYDATASTRUCT
    {
        public IntPtr dwData;
        public int cbData;
        public IntPtr lpData;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr FindWindow(string? lpClassName, string lpWindowName);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern IntPtr SendMessage(IntPtr hWnd, uint msg, IntPtr wParam, ref COPYDATASTRUCT lParam);

    [DllImport("gdi32.dll")]
    public static extern IntPtr CreateRoundRectRgn(int x1, int y1, int x2, int y2, int w, int h);

    [DllImport("user32.dll")]
    public static extern int SetWindowRgn(IntPtr hWnd, IntPtr hRgn, bool redraw);

    [DllImport("user32.dll")]
    public static extern bool DestroyIcon(IntPtr hIcon);
}
