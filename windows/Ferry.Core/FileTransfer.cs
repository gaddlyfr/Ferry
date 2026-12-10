using System.Security.Cryptography;
using System.Text;

namespace Ferry.Core;

/// <summary>
/// Odbiór plików: do Pobrane\Ferry (paczki) albo dokładnie pod wskazaną ścieżkę (folder synchronizowany).
/// PROTOCOL 4, 4.1, 6.1 (wznawianie), 6.3 (sync).
/// </summary>
public sealed class FileReceiver(string directory, Guid transferId, string peerName, Dictionary<string, string>? topLevel = null) : IDisposable
{
    public sealed class Failure(string code) : Exception(code)
    {
        public string Code { get; } = code;
    }

    public static readonly TimeSpan PartialLifetime = TimeSpan.FromHours(24);

    public string Directory { get; } = directory;
    public Guid TransferId { get; } = transferId;
    public string PeerName { get; } = peerName;
    public List<string> Saved { get; } = [];
    /// <summary>Bajty zapisane w tej sesji + już obecne w plikach wznawianych.</summary>
    public long TotalBytes { get; private set; }
    /// <summary>Pierwszy człon ścieżki → nazwa po rozwiązaniu konfliktów (pamiętane dla paczki między połączeniami).</summary>
    public Dictionary<string, string> TopLevel { get; } = topLevel ?? new();

    private string? _path;
    private string? _exactTarget;
    private DateTime? _exactModified;
    private long _expected, _written;
    private string? _temp;
    private bool _keepOnAbort;
    private FileStream? _stream;
    private IncrementalHash? _hash;

    /// <summary>Klucz wznawiania: 32 znaki hex, małe litery (PROTOCOL 6.1).</summary>
    public static bool IsValidKey(string? key) =>
        key is { Length: 32 } && key.All(c => c is >= '0' and <= '9' or >= 'a' and <= 'f');

    /// <summary>Zaczyna plik. Zwraca, ile bajtów już jest (wznawianie) — nadawca je pomija.</summary>
    /// <param name="exactTarget">Dokładna ścieżka (sync): poprzednia wersja do Kosza, czas modyfikacji jak u nadawcy.</param>
    public long Begin(string name, long size, string? key = null, string? exactTarget = null, DateTime? modified = null)
    {
        Abort();
        var tempDirectory = exactTarget != null ? Path.GetDirectoryName(exactTarget)! : Directory;
        try { System.IO.Directory.CreateDirectory(tempDirectory); } catch (Exception) { throw new Failure("io"); }
        var resumable = IsValidKey(key);
        _temp = Path.Combine(tempDirectory, resumable ? $".ferry-{key}.part" : $".ferry-{Guid.NewGuid()}.part");
        _keepOnAbort = resumable;
        _hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        long existing = 0;
        try
        {
            if (resumable && File.Exists(_temp) && new FileInfo(_temp).Length <= size) existing = new FileInfo(_temp).Length;
            _stream = new FileStream(_temp, existing > 0 ? FileMode.Open : FileMode.Create, FileAccess.ReadWrite, FileShare.None, 1 << 16);
            if (existing > 0)
            {
                // Suma kontrolna obejmuje cały plik — liczymy ją także z części odebranej wcześniej.
                var buffer = new byte[1 << 20];
                long remaining = existing;
                while (remaining > 0)
                {
                    int read = _stream.Read(buffer, 0, (int)Math.Min(buffer.Length, remaining));
                    if (read == 0) break;
                    _hash.AppendData(buffer, 0, read);
                    remaining -= read;
                }
                existing -= remaining;
                _stream.SetLength(existing);
                _stream.Seek(existing, SeekOrigin.Begin);
            }
        }
        catch (Exception)
        {
            throw new Failure("io");
        }
        _path = FileNames.Sanitize(name);
        _exactTarget = exactTarget;
        _exactModified = modified;
        _expected = size;
        _written = existing;
        TotalBytes += existing;
        return existing;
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
        if (_exactTarget != null) return PlaceExact(temp, _exactTarget, _exactModified);
        var parts = FileNames.Components(_path).ToList();
        var first = parts[0];
        parts.RemoveAt(0);
        if (!TopLevel.TryGetValue(first, out var resolved))
        {
            resolved = FileNames.Unique(first, Directory);
            TopLevel[first] = resolved;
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

    private string PlaceExact(string temp, string target, DateTime? modified)
    {
        try
        {
            if (File.Exists(target)) Trash.Move(target);
            File.Move(temp, target, true);
            if (modified is { } m) File.SetLastWriteTimeUtc(target, m);
        }
        catch (Exception)
        {
            TryDelete(temp);
            throw new Failure("io");
        }
        if (!Saved.Contains(target)) Saved.Add(target);
        return target;
    }

    /// <summary>Przerywa bieżący plik: wznawialny zostaje na dysku, zwykły jest usuwany.</summary>
    public void Abort()
    {
        _stream?.Dispose();
        _stream = null;
        _hash?.Dispose();
        _hash = null;
        if (_temp != null && !_keepOnAbort) TryDelete(_temp);
        _temp = null;
    }

    /// <summary>Usuwa porzucone pliki .ferry-*.part starsze niż doba.</summary>
    public static void RemoveStalePartials(string directory, DateTime? now = null)
    {
        if (!System.IO.Directory.Exists(directory)) return;
        foreach (var file in System.IO.Directory.EnumerateFiles(directory, ".ferry-*.part"))
            if ((now ?? DateTime.UtcNow) - File.GetLastWriteTimeUtc(file) > PartialLifetime) TryDelete(file);
    }

    private static void TryDelete(string path)
    {
        try { File.Delete(path); } catch { /* trudno */ }
    }

    public void Dispose() => Abort();
}

/// <summary>Kosz: na Windows prawdziwy Kosz (przez Ferry na Windows ustawiany w <see cref="Mover"/>), inaczej zwykłe usunięcie.</summary>
public static class Trash
{
    /// <summary>Aplikacja Windows podstawia przenoszenie do Kosza; domyślnie (testy, CLI) — usunięcie.</summary>
    public static Action<string> Mover { get; set; } = path =>
    {
        if (System.IO.Directory.Exists(path)) System.IO.Directory.Delete(path, true);
        else File.Delete(path);
    };

    public static void Move(string path) => Mover(path);
}

/// <summary>Lista plików do wysłania (foldery rozwinięte rekurencyjnie, ścieżki z „/”).</summary>
public static class FileSender
{
    public sealed record Item(string Path, string RelativePath, long Size, DateTime Modified)
    {
        /// <summary>Klucz wznawiania (PROTOCOL 6.1): SHA-256 z „id|ścieżka|rozmiar|czas”, pierwsze 16 bajtów.</summary>
        public string ResumeKey(string senderId)
        {
            var millis = new DateTimeOffset(DateTime.SpecifyKind(Modified, DateTimeKind.Utc)).ToUnixTimeMilliseconds();
            var hash = SHA256.HashData(Encoding.UTF8.GetBytes($"{senderId}|{RelativePath}|{Size}|{millis}"));
            return FerryCrypto.Hex(hash.AsSpan(0, 16));
        }
    }

    public static List<Item> Collect(IEnumerable<string> paths)
    {
        var items = new List<Item>();
        foreach (var raw in paths)
        {
            var path = System.IO.Path.TrimEndingDirectorySeparator(System.IO.Path.GetFullPath(raw));
            if (File.Exists(path))
            {
                var info = new FileInfo(path);
                items.Add(new Item(path, System.IO.Path.GetFileName(path), info.Length, info.LastWriteTimeUtc));
            }
            else if (System.IO.Directory.Exists(path))
            {
                var name = System.IO.Path.GetFileName(path);
                var children = new List<Item>();
                var options = new EnumerationOptions { RecurseSubdirectories = true, AttributesToSkip = FileAttributes.ReparsePoint, IgnoreInaccessible = true };
                foreach (var file in System.IO.Directory.EnumerateFiles(path, "*", options))
                {
                    var fileName = System.IO.Path.GetFileName(file);
                    if (fileName is ".DS_Store" or "Thumbs.db" or "desktop.ini") continue;
                    var relative = System.IO.Path.GetRelativePath(path, file).Replace('\\', '/');
                    var info = new FileInfo(file);
                    children.Add(new Item(file, $"{name}/{relative}", info.Length, info.LastWriteTimeUtc));
                }
                items.AddRange(children.OrderBy(i => i.RelativePath, StringComparer.Ordinal));
            }
        }
        return items;
    }
}

/// <summary>Odbiór obrazka ze schowka (PROTOCOL 6.2).</summary>
public sealed class ImageReceiver(long expected)
{
    private readonly MemoryStream _data = new();

    public void Append(byte[] chunk)
    {
        if (_data.Length + chunk.Length > expected) throw new FerryException(FerryError.Protocol, "za dużo danych");
        _data.Write(chunk);
    }

    /// <summary>PNG, jeśli rozmiar i suma się zgadzają.</summary>
    public byte[]? Finish(string sha256)
    {
        var bytes = _data.ToArray();
        return bytes.Length == expected && string.Equals(FerryCrypto.Hex(SHA256.HashData(bytes)), sha256, StringComparison.OrdinalIgnoreCase)
            ? bytes : null;
    }
}
