using System.Security.Cryptography;
using System.Text;

namespace Ferry.Core;

/// <summary>Folder synchronizowany na dysku: skanowanie (z pamięcią sum), bezpieczne ścieżki, usuwanie do Kosza.</summary>
public sealed class SyncFolder(string root)
{
    public string Root { get; } = Path.GetFullPath(root);
    private readonly Dictionary<string, (long Size, double Mtime, string Sha)> _cache = new();

    /// <summary>Pomijane: ukryte, tymczasowe Ferry i Office, pliki systemowe (PROTOCOL 6.3).</summary>
    public static bool IsIgnored(string name) =>
        name.StartsWith('.') || name.StartsWith("~$") || name.Equals("Thumbs.db", StringComparison.OrdinalIgnoreCase)
        || name.Equals("desktop.ini", StringComparison.OrdinalIgnoreCase);

    /// <summary>Ścieżka względna → pełna ścieżka; null, gdy niebezpieczna.</summary>
    public string? PathFor(string path)
    {
        if (FileNames.Sanitize(path) != path || FileNames.Components(path).Any(IsIgnored)) return null;
        return Path.Combine([Root, .. FileNames.Components(path)]);
    }

    public static double ToMtime(DateTime utc) => (utc - DateTime.UnixEpoch).TotalSeconds;
    public static DateTime FromMtime(double mtime) => DateTime.UnixEpoch.AddSeconds(mtime);

    private HashSet<string> _skipped = [];

    /// <summary>Pominięte w ostatnim skanie, bo nie dało się ich odczytać: pliki i foldery (z „/” na końcu). Synchronizacja nie
    /// traktuje ich jako usuniętych — wcześniej plik zablokowany przez inny program znikał z listy i mógł zostać usunięty po drugiej stronie.</summary>
    public IReadOnlySet<string> Skipped { get { lock (_cache) return _skipped; } }

    public Dictionary<string, SyncEntry> Scan()
    {
        Directory.CreateDirectory(Root);
        var result = new Dictionary<string, SyncEntry>();
        var skipped = new HashSet<string>();
        foreach (var file in Walk(Root, dir => skipped.Add(Path.GetRelativePath(Root, dir).Replace('\\', '/') + "/")))
        {
            var path = Path.GetRelativePath(Root, file).Replace('\\', '/');
            if (FileNames.Sanitize(path) != path) continue;
            FileInfo info;
            try { info = new FileInfo(file); } catch (Exception) { skipped.Add(path); continue; }
            var mtime = ToMtime(info.LastWriteTimeUtc);
            string sha;
            lock (_cache)
            {
                if (_cache.TryGetValue(path, out var c) && c.Size == info.Length && c.Mtime == mtime) { sha = c.Sha; goto found; }
            }
            var computed = Hash(file);
            if (computed == null)
            {
                if (File.Exists(file)) skipped.Add(path); // istnieje, ale nieczytelny (np. zablokowany)
                continue;
            }
            sha = computed;
            lock (_cache) _cache[path] = (info.Length, mtime, sha);
            found:
            result[path] = new SyncEntry(path, info.Length, mtime, sha);
        }
        lock (_cache) _skipped = skipped;
        return result;
    }

    private static IEnumerable<string> Walk(string directory, Action<string>? unreadable = null)
    {
        IEnumerable<string> files, dirs;
        try
        {
            files = Directory.EnumerateFiles(directory).ToList();
            dirs = Directory.EnumerateDirectories(directory).ToList();
        }
        catch (Exception)
        {
            unreadable?.Invoke(directory);
            yield break;
        }
        foreach (var f in files)
        {
            var info = new FileInfo(f);
            if (IsIgnored(info.Name) || info.Attributes.HasFlag(FileAttributes.ReparsePoint) || info.Attributes.HasFlag(FileAttributes.Hidden)) continue;
            yield return f;
        }
        foreach (var d in dirs)
        {
            var info = new DirectoryInfo(d);
            if (IsIgnored(info.Name) || info.Attributes.HasFlag(FileAttributes.ReparsePoint)) continue;
            foreach (var f in Walk(d, unreadable)) yield return f;
        }
    }

    /// <summary>Szybki „odcisk” stanu (bez sum).</summary>
    public string Signature()
    {
        if (!Directory.Exists(Root)) return "";
        var parts = Walk(Root).Select(f => { var i = new FileInfo(f); return $"{f}|{i.Length}|{i.LastWriteTimeUtc.Ticks}"; }).Order(StringComparer.Ordinal);
        // Skrót zamiast całej listy (przy tysiącach plików lista w pamięci co 5 s).
        return FerryCrypto.Hex(SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(string.Join('\n', parts))));
    }

    public static string? Hash(string file)
    {
        try
        {
            using var stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 1 << 16);
            return FerryCrypto.Hex(SHA256.HashData(stream));
        }
        catch (Exception)
        {
            return null;
        }
    }

    /// <summary>Plik do Kosza (puste foldery po nim też znikają).</summary>
    public void Delete(string path)
    {
        var full = PathFor(path);
        if (full == null || !File.Exists(full)) return;
        try { Trash.Move(full); } catch (Exception) { /* trudno */ }
        var folder = Path.GetDirectoryName(full);
        while (folder != null && folder.Length > Root.Length && Directory.Exists(folder) && !Directory.EnumerateFileSystemEntries(folder).Any())
        {
            try { Directory.Delete(folder); } catch (Exception) { break; }
            folder = Path.GetDirectoryName(folder);
        }
        lock (_cache) _cache.Remove(path);
    }

    public void Move(string path, string newPath)
    {
        var from = PathFor(path);
        var to = PathFor(newPath);
        if (from == null || to == null) throw new FerryException(FerryError.Remote, "bad-name");
        Directory.CreateDirectory(Path.GetDirectoryName(to)!);
        File.Move(from, to, true);
    }
}
