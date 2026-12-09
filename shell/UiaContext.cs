// AI ghost context: the text visible around the focused field (the "post above").
// Windows UI Automation - the same channel screen readers use, so Chrome/Edge/Firefox
// expose page text through it. Read on focus, pushed to the engine (ai-context),
// kept in memory only, never written to disk. UIA calls never throw past Read().
using System.Text;
using System.Windows.Automation;

namespace Clavo.Shell;

internal static class UiaContext
{
    private const int MaxElements = 300;

    internal static string Read(int maxChars)
    {
        try
        {
            var el = AutomationElement.FocusedElement;
            if (el == null) return "";
            if (IsSelf(el)) return "";
            var sb = new StringBuilder(Math.Min(maxChars, 4096));
            var count = 0;
            var walker = TreeWalker.ContentViewWalker;
            AutomationElement? node = el;
            for (var up = 0; up < 4 && node != null && sb.Length < maxChars && count < MaxElements; up++)
            {
                var parent = walker.GetParent(node);
                if (parent == null || parent == AutomationElement.RootElement) break;
                CollectText(parent, sb, maxChars, 0, 3, ref count);
                node = parent;
            }
            var s = sb.ToString().Trim();
            return s.Length > maxChars ? s.Substring(s.Length - maxChars) : s;
        }
        catch { return ""; }
    }

    private static bool IsSelf(AutomationElement el)
    {
        try { return el.Current.ProcessId == Environment.ProcessId; } catch { return false; }
    }

    private static void CollectText(AutomationElement el, StringBuilder sb, int maxChars, int depth, int maxDepth, ref int count)
    {
        if (sb.Length >= maxChars || depth > maxDepth || count >= MaxElements) return;
        try
        {
            count++;
            if (el.TryGetCurrentPattern(TextPattern.Pattern, out var tp))
            {
                var t = ((TextPattern)tp).DocumentRange.GetText(400);
                if (!string.IsNullOrWhiteSpace(t))
                {
                    var v = t.Trim();
                    if (v.Length > 1) { sb.Append(v); sb.Append(' '); }
                }
            }
            var child = TreeWalker.ContentViewWalker.GetFirstChild(el);
            while (child != null && sb.Length < maxChars && count < MaxElements)
            {
                CollectText(child, sb, maxChars, depth + 1, maxDepth, ref count);
                child = TreeWalker.ContentViewWalker.GetNextSibling(child);
            }
        }
        catch { }
    }
}
