using System.Globalization;
using System.Text;

namespace Ferry.Core;

/// <summary>Bezpieczne nazwy odbieranych plików (docs/PROTOCOL.md, 4.1) — jak w wersji na Maca.</summary>
public static class FileNames
{
    public const string Fallback = "plik";
    private const string Forbidden = "<>:\"|?*";
    private static readonly HashSet<string> Reserved = BuildReserved();

    private static HashSet<string> BuildReserved()
    {
        var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "con", "prn", "aux", "nul" };
        for (int i = 1; i <= 9; i++) { names.Add($"com{i}"); names.Add($"lpt{i}"); }
        return names;
    }

    /// <summary>Ścieżka względna z „/”, bez „..”, znaków niedozwolonych i nazw zastrzeżonych. Nigdy pusta.</summary>
    public static string Sanitize(string name)
    {
        var parts = name.Split('/', '\\').Select(CleanComponent).Where(p => p != null).ToList();
        return parts.Count == 0 ? Fallback : string.Join('/', parts);
    }

    public static string[] Components(string sanitized) => sanitized.Split('/', StringSplitOptions.RemoveEmptyEntries);

    private static string? CleanComponent(string raw)
    {
        var builder = new StringBuilder();
        foreach (var rune in raw.EnumerateRunes())
        {
            if (rune.Value < 0x20 || rune.Value == 0x7F) continue;
            if (rune.IsAscii && Forbidden.Contains((char)rune.Value)) continue;
            builder.Append(rune.ToString());
        }
        var text = builder.ToString().TrimEnd('.', ' ');
        if (text.Length == 0) return null;
        var stem = text.Split('.', 2)[0];
        if (Reserved.Contains(stem)) text = "_" + text;
        var info = new StringInfo(text);
        if (info.LengthInTextElements > 200) text = info.SubstringByTextElements(0, 200);
        return text;
    }

    /// <summary>Pierwsza wolna nazwa w katalogu: „a.txt”, „a (1).txt”, „a (2).txt”…</summary>
    public static string Unique(string name, string directory)
    {
        bool Exists(string n) => File.Exists(Path.Combine(directory, n)) || Directory.Exists(Path.Combine(directory, n));
        if (!Exists(name)) return name;
        var (stem, ext) = Split(name);
        for (int i = 1; ; i++)
        {
            var candidate = $"{stem} ({i}){ext}";
            if (!Exists(candidate)) return candidate;
        }
    }

    /// <summary>„raport.pdf” → („raport”, „.pdf”); „.bashrc” → („.bashrc”, „”).</summary>
    public static (string Stem, string Ext) Split(string name)
    {
        int dot = name.LastIndexOf('.');
        return dot <= 0 ? (name, "") : (name[..dot], name[dot..]);
    }
}
