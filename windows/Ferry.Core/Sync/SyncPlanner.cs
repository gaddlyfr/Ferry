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
        double mtime = json["mtime"] is JsonValue v && v.TryGetValue<double>(out var d) ? d : 0;
        return new SyncEntry(path, size, mtime, hash.ToLowerInvariant());
    }
}

public enum SyncKind { Pull, Push, DeleteLocal, DeleteRemote, Conflict }

public sealed record SyncAction(SyncKind Kind, string Path);

/// <summary>Porównanie trzech stanów: lokalny (L), zdalny (R) i baza po ostatniej synchronizacji (B) — PROTOCOL 6.3.</summary>
public static class SyncPlanner
{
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

/// <summary>Wynik jednej rundy synchronizacji.</summary>
public sealed record SyncReport(int Pulled, int Pushed, int Deleted, int Conflicts)
{
    public bool IsEmpty => Pulled + Pushed + Deleted + Conflicts == 0;
}
