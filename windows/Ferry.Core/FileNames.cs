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
        return Limited(text);
    }

    /// <summary>Najwyżej 200 znaków (PROTOCOL 4.1) i 255 jednostek UTF-16 (limit NTFS — nazwa, która może istnieć na dysku, zostaje bez zmian, więc Ferry Sync nic nie „gubi”), z zachowanym rozszerzeniem.
    /// Wcześniej ucinane od końca — znikało rozszerzenie, a 200 „znaków” z emoji mogło przekroczyć limit NTFS.</summary>
    public static string Limited(string name, int maxCharacters = 200, int maxUnits = 255)
    {
        var info = new StringInfo(name);
        if (info.LengthInTextElements <= maxCharacters && name.Length <= maxUnits) return name;
        var (stem, ext) = Split(name);
        if (new StringInfo(ext).LengthInTextElements > 20) (stem, ext) = (name, "");
        int extCount = new StringInfo(ext).LengthInTextElements;
        var elements = new StringInfo(stem);
        var kept = new StringBuilder();
        int count = 0;
        for (int i = 0; i < elements.LengthInTextElements; i++)
        {
            var element = elements.SubstringByTextElements(i, 1);
            if (count + 1 + extCount > maxCharacters || kept.Length + element.Length + ext.Length > maxUnits) break;
            kept.Append(element);
            count++;
        }
        var trimmed = kept.ToString().TrimEnd('.', ' ');
        return (trimmed.Length == 0 ? Fallback : trimmed) + ext;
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
