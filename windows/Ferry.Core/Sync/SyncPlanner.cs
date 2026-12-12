using System.Text.Json.Nodes;

namespace Ferry.Core;

/// <summary>Plik w folderze synchronizowanym (PROTOCOL 6.3).</summary>
public sealed record SyncEntry(string Path, long Size, double Mtime, string Sha256)
{
    public JsonObject ToJson() => new() { ["path"] = Path, ["size"] = Size, ["mtime"] = Mtime, ["sha256"] = Sha256 };

    public static SyncEntry? Parse(JsonObject json)
    {
        var path = FerryNode.Str(json, "path");
        var hash = FerryNode.Str(json, "sha256");
        var size = FerryNode.Long(json, "size");
        if (path == null || hash == null || size < 0) return null;
        double mtime = FerryNode.Double(json, "mtime") ?? 0;
        return new SyncEntry(path, size, mtime, hash.ToLowerInvariant());
    }
}

public enum SyncKind { Pull, Push, DeleteLocal, DeleteRemote, Conflict }

public sealed record SyncAction(SyncKind Kind, string Path);

/// <summary>Porównanie trzech stanów: lokalny (L), zdalny (R) i baza po ostatniej synchronizacji (B) — PROTOCOL 6.3.</summary>
public static class SyncPlanner
{
    /// <summary>Bez zmian dotyczących plików pominiętych przy skanowaniu (nieczytelne pliki, foldery z „/” na końcu) — po obu stronach.</summary>
    public static List<SyncAction> WithoutSkipped(List<SyncAction> actions, IReadOnlySet<string> skipped)
    {
        if (skipped.Count == 0) return actions;
        var folders = skipped.Where(s => s.EndsWith('/')).ToList();
        return actions.Where(a => !skipped.Contains(a.Path) && !folders.Any(f => a.Path.StartsWith(f, StringComparison.Ordinal))).ToList();
    }

    /// <summary>Nowa baza z zachowaniem wpisów plików pominiętych w tej rundzie (wrócą do porównania, gdy będą czytelne).</summary>
    public static Dictionary<string, string> Base(IReadOnlyDictionary<string, string> local, IReadOnlyDictionary<string, string> remote,
        IReadOnlyDictionary<string, string> previous, IReadOnlySet<string> skipped)
    {
        var result = Base(local, remote);
        if (skipped.Count == 0) return result;
        var folders = skipped.Where(s => s.EndsWith('/')).ToList();
        foreach (var (path, hash) in previous)
            if (!result.ContainsKey(path) && (skipped.Contains(path) || folders.Any(f => path.StartsWith(f, StringComparison.Ordinal))))
                result[path] = hash;
        return result;
    }

    /// <summary>Od tylu plików w bazie pusty folder po jednej stronie traktujemy jako zniknięty folder, nie celowe usunięcie.</summary>
    public const int VanishedFolderMinimum = 5;

    /// <summary>Zabezpieczenie przed utratą danych: folder po jednej stronie jest pusty, choć po ostatniej synchronizacji było
    /// w nim wiele plików (przeniesiony, usunięty, odłączony dysk, nieudany odczyt) — wtedy nie usuwamy wszystkiego po drugiej
    /// stronie, tylko przywracamy pliki do pustego folderu.</summary>
    public static List<SyncAction> ProtectVanishedFolder(List<SyncAction> actions, IReadOnlyDictionary<string, string> local,
        IReadOnlyDictionary<string, string> remote, IReadOnlyDictionary<string, string> @base)
    {
        if (@base.Count < VanishedFolderMinimum || (local.Count > 0 && remote.Count > 0)) return actions;
        return actions.Select(a => a.Kind switch
        {
            SyncKind.DeleteRemote when local.Count == 0 => a with { Kind = SyncKind.Pull },
            SyncKind.DeleteLocal when remote.Count == 0 => a with { Kind = SyncKind.Push },
            _ => a,
        }).ToList();
    }

    public static List<SyncAction> Plan(IReadOnlyDictionary<string, string> local, IReadOnlyDictionary<string, string> remote,
        IReadOnlyDictionary<string, string> @base)
    {
        var actions = new List<SyncAction>();
        foreach (var path in local.Keys.Union(remote.Keys).Order(StringComparer.Ordinal))
        {
            local.TryGetValue(path, out var l);
            remote.TryGetValue(path, out var r);
            @base.TryGetValue(path, out var b);
            if (l != null && r != null && l == r) continue;
            if (l != null && r == null) actions.Add(new(l == b ? SyncKind.DeleteLocal : SyncKind.Push, path));
            else if (l == null && r != null) actions.Add(new(r == b ? SyncKind.DeleteRemote : SyncKind.Pull, path));
            else if (l != null && r != null)
                actions.Add(new(l == b ? SyncKind.Pull : r == b ? SyncKind.Push : SyncKind.Conflict, path));
        }
        return actions;
    }

    /// <summary>Zmiany nadpisujące albo usuwające moje pliki — wymagają zgody przy „Pytaj…” (PROTOCOL 8.2).</summary>
    public static List<SyncAction> Risky(IEnumerable<SyncAction> actions, IReadOnlySet<string> local) =>
        actions.Where(a => a.Kind == SyncKind.DeleteLocal || a.Kind == SyncKind.Pull && local.Contains(a.Path)).ToList();

    /// <summary>Odmowa: mój plik zostaje i idzie na drugą stronę (zamiast nadpisania / usunięcia u mnie).</summary>
    public static List<SyncAction> KeepLocal(IEnumerable<SyncAction> actions, IReadOnlySet<string> local) =>
        actions.Select(a => a.Kind == SyncKind.DeleteLocal || a.Kind == SyncKind.Pull && local.Contains(a.Path)
            ? new SyncAction(SyncKind.Push, a.Path) : a).ToList();

    /// <summary>Runda usuwająca naraz tyle moich plików zawsze pyta (bezpieczeństwo), także bez „Pytaj…”.</summary>
    public const int MassDeletion = 20;

    public static bool IsMassDeletion(IEnumerable<SyncAction> actions) => actions.Count(a => a.Kind == SyncKind.DeleteLocal) >= MassDeletion;

    /// <summary>Nowa baza: ścieżki takie same po obu stronach.</summary>
    public static Dictionary<string, string> Base(IReadOnlyDictionary<string, string> local, IReadOnlyDictionary<string, string> remote) =>
        local.Where(p => remote.TryGetValue(p.Key, out var r) && r == p.Value).ToDictionary(p => p.Key, p => p.Value);

    /// <summary>„raport.pdf” → „raport (konflikt PC).pdf”.</summary>
    public static string ConflictName(string path, string device)
    {
        var parts = path.Split('/').ToList();
        var (stem, ext) = FileNames.Split(parts[^1]);
        var safe = FileNames.Sanitize(device).Replace('/', ' ');
        parts[^1] = $"{stem} (konflikt {safe}){ext}";
        return string.Join('/', parts);
    }
}

/// <summary>Runda wymaga decyzji użytkownika — pytamy bez otwartego połączenia, potem nowa runda z decyzją.</summary>
public sealed class SyncNeedsApprovalException(List<SyncAction> actions) : Exception("Synchronizacja czeka na decyzję")
{
    public List<SyncAction> Actions { get; } = actions;
}

/// <summary>Wynik jednej rundy synchronizacji.</summary>
public sealed record SyncReport(int Pulled, int Pushed, int Deleted, int Conflicts)
{
    public bool IsEmpty => Pulled + Pushed + Deleted + Conflicts == 0;
}
