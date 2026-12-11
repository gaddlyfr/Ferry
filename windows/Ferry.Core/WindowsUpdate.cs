using System.Security.Cryptography;
using System.Text.Json.Nodes;

namespace Ferry.Core;

/// <summary>Najnowsze wydanie z GitHuba: wersja i plik .exe dla Windows (z sumą SHA-256, jeśli GitHub ją podaje).</summary>
public sealed record WindowsRelease(Version Version, string Tag, string PageUrl, string? ExeUrl, string? Sha256, long Size)
{
    /// <summary>Odpowiedź API GitHuba (releases/latest) → wydanie. Plik: pierwszy *-Windows.exe.</summary>
    public static WindowsRelease? Parse(string json)
    {
        try
        {
            if (JsonNode.Parse(json) is not JsonObject root) return null;
            var tag = FerryNode.Str(root, "tag_name") ?? "";
            if (!Version.TryParse(tag.TrimStart('v', 'V'), out var version)) return null;
            version = new Version(version.Major, version.Minor, Math.Max(version.Build, 0));
            string? url = null, sha = null;
            long size = 0;
            if (root["assets"] is JsonArray assets)
                foreach (var node in assets)
                {
                    if (node is not JsonObject asset) continue;
                    var name = FerryNode.Str(asset, "name") ?? "";
                    if (!name.EndsWith("-Windows.exe", StringComparison.OrdinalIgnoreCase)) continue;
                    url = FerryNode.Str(asset, "browser_download_url");
                    var digest = FerryNode.Str(asset, "digest");
                    sha = digest is { } d && d.StartsWith("sha256:") ? d[7..].ToLowerInvariant() : null;
                    size = FerryNode.Long(asset, "size");
                    break;
                }
            return new WindowsRelease(version, tag, FerryNode.Str(root, "html_url") ?? "", url != null && IsTrusted(url) ? url : null, sha, size);
        }
        catch (Exception)
        {
            return null;
        }
    }

    /// <summary>Lista wydań z API GitHuba (releases?per_page=…) → najnowsze z plikiem dla Windows. Wersje na Maca i Windows
    /// mogą się różnić — wydanie tylko z paczką dla Maca pomijamy. Bez żadnego z exe: najnowsze (strona wydania).</summary>
    public static WindowsRelease? ParseList(string json)
    {
        try
        {
            if (JsonNode.Parse(json) is not JsonArray list) return null;
            WindowsRelease? first = null;
            foreach (var node in list)
            {
                if (node is not JsonObject release) continue;
                if (release["draft"] is JsonValue d && d.TryGetValue<bool>(out var draft) && draft) continue;
                if (release["prerelease"] is JsonValue p && p.TryGetValue<bool>(out var pre) && pre) continue;
                if (Parse(release.ToJsonString()) is not { } parsed) continue;
                if (parsed.ExeUrl != null) return parsed;
                first ??= parsed;
            }
            return first;
        }
        catch (Exception)
        {
            return null;
        }
    }

    /// <summary>Pobieramy tylko z GitHuba po HTTPS.</summary>
    public static bool IsTrusted(string url) =>
        Uri.TryCreate(url, UriKind.Absolute, out var uri) && uri.Scheme == Uri.UriSchemeHttps
        && (uri.Host == "github.com" || uri.Host.EndsWith(".githubusercontent.com"));
}

/// <summary>Pobranie, sprawdzenie i podmiana Ferry.exe (działającego pliku nie da się nadpisać, ale można zmienić mu nazwę).</summary>
public static class WindowsUpdater
{
    public const string OldSuffix = ".old";

    /// <summary>Pobiera plik do folderu tymczasowego i sprawdza go. Zwraca ścieżkę pobranego pliku.</summary>
    public static async Task<string> DownloadAsync(WindowsRelease release, HttpClient http, string directory, CancellationToken cancel = default)
    {
        if (release.ExeUrl == null) throw new FerryException(FerryError.Remote, "missing");
        Directory.CreateDirectory(directory);
        var target = Path.Combine(directory, $"Ferry-{release.Version.ToString(3)}-update.exe");
        await using (var response = await http.GetStreamAsync(release.ExeUrl, cancel))
        await using (var file = File.Create(target))
            await response.CopyToAsync(file, cancel);
        Verify(target, release);
        return target;
    }

    /// <summary>Plik Windows (nagłówek MZ), sensowny rozmiar i suma SHA-256 zgodna z GitHubem.</summary>
    public static void Verify(string path, WindowsRelease release)
    {
        var info = new FileInfo(path);
        if (info.Length < 64 * 1024 || (release.Size > 0 && info.Length != release.Size))
            throw new FerryException(FerryError.Remote, "checksum", "Pobrany plik ma zły rozmiar.");
        using (var stream = File.OpenRead(path))
        {
            Span<byte> header = stackalloc byte[2];
            if (stream.Read(header) != 2 || header[0] != (byte)'M' || header[1] != (byte)'Z')
                throw new FerryException(FerryError.Remote, "checksum", "Pobrany plik nie jest programem Windows.");
        }
        if (release.Sha256 != null)
        {
            using var stream = File.OpenRead(path);
            if (!string.Equals(FerryCrypto.Hex(SHA256.HashData(stream)), release.Sha256, StringComparison.OrdinalIgnoreCase))
                throw new FerryException(FerryError.Remote, "checksum", "Suma kontrolna pobranego pliku się nie zgadza.");
        }
    }

    /// <summary>Działający plik → *.old, nowy na jego miejsce. Przy błędzie przywraca stary.</summary>
    public static void Replace(string currentExe, string downloaded)
    {
        var old = currentExe + OldSuffix;
        if (File.Exists(old)) File.Delete(old);
        File.Move(currentExe, old);
        try
        {
            File.Move(downloaded, currentExe);
        }
        catch
        {
            File.Move(old, currentExe);
            throw;
        }
    }

    /// <summary>Po uruchomieniu nowej wersji: usuwa *.old (stary proces może jeszcze chwilę trzymać plik).</summary>
    public static async Task CleanupAsync(string currentExe)
    {
        var old = currentExe + OldSuffix;
        for (int attempt = 0; attempt < 20 && File.Exists(old); attempt++)
        {
            try { File.Delete(old); } catch (Exception) { await Task.Delay(500); }
        }
    }
}
