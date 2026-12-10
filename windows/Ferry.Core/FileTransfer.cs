using System.Security.Cryptography;

namespace Ferry.Core;

/// <summary>Odbiór paczki plików do Pobrane\Ferry (PROTOCOL 4, 4.1).</summary>
public sealed class FileReceiver(string directory, Guid transferId, string peerName) : IDisposable
{
    public sealed class Failure(string code) : Exception(code)
    {
        public string Code { get; } = code;
    }

    public string Directory { get; } = directory;
    public Guid TransferId { get; } = transferId;
    public string PeerName { get; } = peerName;
    public List<string> Saved { get; } = [];
    public long TotalBytes { get; private set; }

    private readonly Dictionary<string, string> _topLevel = new();
    private string? _path;
    private long _expected, _written;
    private string? _temp;
    private FileStream? _stream;
    private IncrementalHash? _hash;

    public void Begin(string name, long size)
    {
        Abort();
        System.IO.Directory.CreateDirectory(Directory);
        _temp = Path.Combine(Directory, $".ferry-{Guid.NewGuid()}.part");
        try
        {
            _stream = new FileStream(_temp, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1 << 16);
        }
        catch (Exception)
        {
            throw new Failure("io");
        }
        _path = FileNames.Sanitize(name);
        _expected = size;
        _written = 0;
        _hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
    }

    public void Append(byte[] data)
    {
        if (_stream == null || _hash == null) throw new FerryException(FerryError.Protocol, "dane bez pliku");
        if (_written + data.Length > _expected) throw new FerryException(FerryError.Protocol, "za dużo danych");
        try { _stream.Write(data); } catch (Exception) { throw new Failure("io"); }
        _hash.AppendData(data);
        _written += data.Length;
        TotalBytes += data.Length;
    }

    /// <summary>Sprawdza rozmiar i SHA-256, przenosi plik na miejsce.</summary>
    public string Finish(string sha256)
    {
        if (_stream == null || _hash == null || _path == null || _temp == null) throw new FerryException(FerryError.Protocol, "file-end bez pliku");
        _stream.Dispose();
        _stream = null;
        var digest = FerryCrypto.Hex(_hash.GetHashAndReset());
        _hash.Dispose();
        _hash = null;
        var temp = _temp;
        _temp = null;
        if (_written != _expected || !string.Equals(digest, sha256, StringComparison.OrdinalIgnoreCase))
        {
            TryDelete(temp);
            throw new Failure("checksum");
        }
        var parts = FileNames.Components(_path).ToList();
        var first = parts[0];
        parts.RemoveAt(0);
        if (!_topLevel.TryGetValue(first, out var resolved))
        {
            resolved = FileNames.Unique(first, Directory);
            _topLevel[first] = resolved;
        }
        var target = Path.Combine(Directory, resolved);
        try
        {
            if (parts.Count > 0)
            {
                var last = parts[^1];
                var folder = Path.Combine([target, .. parts.Take(parts.Count - 1)]);
                System.IO.Directory.CreateDirectory(folder);
                target = Path.Combine(folder, FileNames.Unique(last, folder));
            }
            File.Move(temp, target);
        }
        catch (Exception)
        {
            TryDelete(temp);
            throw new Failure("io");
        }
        var shown = Path.Combine(Directory, resolved);
        if (!Saved.Contains(shown)) Saved.Add(shown);
        return target;
    }

    /// <summary>Usuwa niedokończony plik tymczasowy.</summary>
    public void Abort()
    {
        _stream?.Dispose();
        _stream = null;
        _hash?.Dispose();
        _hash = null;
        if (_temp != null) TryDelete(_temp);
        _temp = null;
    }

    private static void TryDelete(string path)
    {
        try { File.Delete(path); } catch { /* trudno */ }
    }

    public void Dispose() => Abort();
}

/// <summary>Lista plików do wysłania (foldery rozwinięte rekurencyjnie, ścieżki z „/”).</summary>
public static class FileSender
{
    public sealed record Item(string Path, string RelativePath, long Size);

    public static List<Item> Collect(IEnumerable<string> paths)
    {
        var items = new List<Item>();
        foreach (var raw in paths)
        {
            var path = Path.TrimEndingDirectorySeparator(Path.GetFullPath(raw));
            if (File.Exists(path))
            {
                items.Add(new Item(path, Path.GetFileName(path), new FileInfo(path).Length));
            }
            else if (Directory.Exists(path))
            {
                var name = Path.GetFileName(path);
                var children = new List<Item>();
                var options = new EnumerationOptions { RecurseSubdirectories = true, AttributesToSkip = FileAttributes.ReparsePoint, IgnoreInaccessible = true };
                foreach (var file in Directory.EnumerateFiles(path, "*", options))
                {
                    var fileName = Path.GetFileName(file);
                    if (fileName is ".DS_Store" or "Thumbs.db" or "desktop.ini") continue;
                    var relative = Path.GetRelativePath(path, file).Replace('\\', '/');
                    children.Add(new Item(file, $"{name}/{relative}", new FileInfo(file).Length));
                }
                items.AddRange(children.OrderBy(i => i.RelativePath, StringComparer.Ordinal));
            }
        }
        return items;
    }
}
