using Ferry.Core;
using Xunit;

namespace Ferry.Core.Tests;

/// <summary>Wznawianie przesyłania (PROTOCOL 6.1), obrazki w schowku i zgodność z wersją 1.0.</summary>
public sealed class ResumeTests : IDisposable
{
    private static int _nextPort = 50800;
    private readonly string _root = Directory.CreateTempSubdirectory("ferry-resume-").FullName;
    private readonly TestHost _hostA = new(), _hostB = new();
    private FerryNode _a = null!, _b = null!;

    private void Make(IReadOnlySet<string>? bCaps = null)
    {
        _a = new FerryNode(new LocalIdentity("aaaa", "PC A"), new PeerStore(Path.Combine(_root, "A")), Path.Combine(_root, "A-dl"), _hostA);
        _b = new FerryNode(new LocalIdentity("bbbb", "Mac B", "mac") { Caps = bCaps ?? Caps.All }, new PeerStore(Path.Combine(_root, "B")),
            Path.Combine(_root, "B-dl"), _hostB);
        _a.Start(Interlocked.Add(ref _nextPort, 20), 20);
        _b.Start(_a.Port + 1, 19);
        FerryNode.RetryDelays = [TimeSpan.FromMilliseconds(200), TimeSpan.FromMilliseconds(200), TimeSpan.FromMilliseconds(200)];
    }

    public void Dispose()
    {
        _a?.Dispose();
        _b?.Dispose();
        try { Directory.Delete(_root, true); } catch { }
    }

    private async Task<PairedPeer> Pair()
    {
        var peer = await _a.PairAsync("127.0.0.1", _b.Port);
        for (int i = 0; i < 100 && _b.Store.Get("aaaa") == null; i++) await Task.Delay(20);
        return peer;
    }

    [Fact]
    public async Task InterruptedTransferResumesWithoutResending()
    {
        Make();
        var peerB = await Pair();
        var folder = Path.Combine(_root, "src", "Projekt");
        Directory.CreateDirectory(folder);
        var big = Enumerable.Range(0, 3 * 1024 * 1024).Select(i => (byte)(i * 31 % 256)).ToArray();
        File.WriteAllBytes(Path.Combine(folder, "film.bin"), big);
        File.WriteAllText(Path.Combine(folder, "z.txt"), "koniec");

        _a.TestDropAfterBytes = 1024 * 1024;
        await _a.SendFilesAsync([folder], peerB, "127.0.0.1", _b.Port);

        var dl = Path.Combine(_root, "B-dl");
        Assert.Equal(big, File.ReadAllBytes(Path.Combine(dl, "Projekt", "film.bin")));
        Assert.Equal("koniec", File.ReadAllText(Path.Combine(dl, "Projekt", "z.txt")));
        Assert.False(Directory.Exists(Path.Combine(dl, "Projekt (1)")));
        Assert.True(_a.TestBytesOnWire < big.Length + 512 * 1024, $"wysłano {_a.TestBytesOnWire}");
        Assert.Empty(Directory.GetFiles(Path.Combine(dl, "Projekt"), "*.part"));
    }

    [Fact]
    public async Task OldPeerWithoutExtensionsStillReceivesFiles()
    {
        Make(Caps.None);
        var peerB = await Pair();
        var file = Path.Combine(_root, "a.txt");
        File.WriteAllText(file, "stara wersja");
        await _a.SendFilesAsync([file], peerB, "127.0.0.1", _b.Port);
        Assert.Equal("stara wersja", File.ReadAllText(Path.Combine(_root, "B-dl", "a.txt")));
        var e = await Assert.ThrowsAsync<FerryException>(() => _a.SendClipboardAsync(ClipboardContent.FromImage([1, 2, 3]), peerB, "127.0.0.1", _b.Port));
        Assert.Equal("unsupported", e.Code);
    }

    [Fact]
    public async Task ClipboardImage()
    {
        Make();
        var peerB = await Pair();
        var png = Enumerable.Range(0, 700 * 1024).Select(i => (byte)(i % 199)).ToArray();
        await _a.SendClipboardAsync(ClipboardContent.FromImage(png), peerB, "127.0.0.1", _b.Port);
        Assert.True(_hostB.Images.TryDequeue(out var got));
        Assert.Equal(png, got);
    }

    [Fact]
    public void StalePartialsAreRemoved()
    {
        var dir = Directory.CreateTempSubdirectory("ferry-stale-").FullName;
        var old = Path.Combine(dir, ".ferry-0123456789abcdef0123456789abcdef.part");
        var fresh = Path.Combine(dir, ".ferry-fedcba9876543210fedcba9876543210.part");
        File.WriteAllBytes(old, [1]);
        File.WriteAllBytes(fresh, [2]);
        File.SetLastWriteTimeUtc(old, DateTime.UtcNow.AddHours(-25));
        FileReceiver.RemoveStalePartials(dir);
        Assert.False(File.Exists(old));
        Assert.True(File.Exists(fresh));
        Directory.Delete(dir, true);
    }
}
