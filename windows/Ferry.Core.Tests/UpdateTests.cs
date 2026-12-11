using Ferry.Core;
using Xunit;

namespace Ferry.Core.Tests;

/// <summary>Automatyczna aktualizacja na Windows: odczyt wydania, sprawdzanie pliku, podmiana.</summary>
public sealed class UpdateTests : IDisposable
{
    private readonly string _dir = Directory.CreateTempSubdirectory("ferry-update-").FullName;

    public void Dispose()
    {
        try { Directory.Delete(_dir, true); } catch { }
    }

    private const string Json = """
        {"tag_name":"v1.2.0","html_url":"https://github.com/gaddlyfr/Ferry/releases/tag/v1.2.0","assets":[
          {"name":"Ferry-1.2.0.zip","browser_download_url":"https://github.com/gaddlyfr/Ferry/releases/download/v1.2.0/Ferry-1.2.0.zip","size":10,"digest":"sha256:aa"},
          {"name":"Ferry-1.2.0-Windows.exe","browser_download_url":"https://github.com/gaddlyfr/Ferry/releases/download/v1.2.0/Ferry-1.2.0-Windows.exe","size":123,"digest":"sha256:ABCDEF"}]}
        """;

    [Fact]
    public void ParsesWindowsAsset()
    {
        var release = WindowsRelease.Parse(Json)!;
        Assert.Equal(new Version(1, 2, 0), release.Version);
        Assert.EndsWith("-Windows.exe", release.ExeUrl);
        Assert.Equal("abcdef", release.Sha256);
        Assert.Equal(123, release.Size);
        Assert.Null(WindowsRelease.Parse(Json.Replace("https://github.com/gaddlyfr/Ferry/releases/download/v1.2.0/Ferry-1.2.0-Windows.exe",
            "http://evil.example/Ferry.exe"))!.ExeUrl);
        Assert.Null(WindowsRelease.Parse("śmieci"));
    }

    [Fact]
    public void PicksNewestReleaseWithWindowsAsset()
    {
        // 1.3.0 tylko na Maca, 1.2.9 to wersja robocza — bierzemy 1.2.0 z exe.
        var list = "[" + MacOnly + "," + Draft + "," + Json + "]";
        var release = WindowsRelease.ParseList(list)!;
        Assert.Equal(new Version(1, 2, 0), release.Version);
        Assert.EndsWith("-Windows.exe", release.ExeUrl);
        // Żadne z exe: najnowsze, bez pliku (tylko strona wydania).
        var none = WindowsRelease.ParseList("[" + MacOnly + "]")!;
        Assert.Equal(new Version(1, 3, 0), none.Version);
        Assert.Null(none.ExeUrl);
        Assert.Null(WindowsRelease.ParseList("{}"));
    }

    private const string MacOnly = """
        {"tag_name":"v1.3.0","html_url":"x","assets":[{"name":"Ferry-1.3.0.zip","browser_download_url":"https://github.com/a.zip"}]}
        """;
    private const string Draft = """
        {"tag_name":"v1.2.9","draft":true,"html_url":"x","assets":[{"name":"Ferry-1.2.9-Windows.exe","browser_download_url":"https://github.com/b.exe"}]}
        """;

    private string MakeExe(string name, byte[] body)
    {
        var path = Path.Combine(_dir, name);
        File.WriteAllBytes(path, [(byte)'M', (byte)'Z', .. body]);
        return path;
    }

    [Fact]
    public void VerifyChecksSizeHeaderAndSha()
    {
        var body = new byte[100_000];
        new Random(1).NextBytes(body);
        var path = MakeExe("new.exe", body);
        var sha = FerryCrypto.Hex(System.Security.Cryptography.SHA256.HashData(File.ReadAllBytes(path)));
        var release = new WindowsRelease(new Version(1, 2, 0), "v1.2.0", "", "https://github.com/x", sha, body.Length + 2);
        WindowsUpdater.Verify(path, release);
        Assert.Throws<FerryException>(() => WindowsUpdater.Verify(path, release with { Sha256 = new string('0', 64) }));
        Assert.Throws<FerryException>(() => WindowsUpdater.Verify(path, release with { Size = 5 }));
        File.WriteAllBytes(path, new byte[100_002]);
        Assert.Throws<FerryException>(() => WindowsUpdater.Verify(path, release with { Sha256 = null, Size = 0 }));
    }

    [Fact]
    public async Task ReplaceSwapsFilesAndCleansUp()
    {
        var current = MakeExe("Ferry.exe", "stara"u8.ToArray());
        var downloaded = MakeExe("Ferry-1.2.0-update.exe", "nowa"u8.ToArray());
        WindowsUpdater.Replace(current, downloaded);
        Assert.Equal("MZnowa", File.ReadAllText(current));
        Assert.Equal("MZstara", File.ReadAllText(current + ".old"));
        await WindowsUpdater.CleanupAsync(current);
        Assert.False(File.Exists(current + ".old"));
    }

    [Fact]
    public void ReplaceRestoresOldOnFailure()
    {
        var current = MakeExe("Ferry.exe", "stara"u8.ToArray());
        Assert.ThrowsAny<Exception>(() => WindowsUpdater.Replace(current, Path.Combine(_dir, "brak.exe")));
        Assert.Equal("MZstara", File.ReadAllText(current));
    }
}
