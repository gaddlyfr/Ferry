using Ferry.Core;
using Xunit;

namespace Ferry.Core.Tests;

/// <summary>Folder synchronizowany (PROTOCOL 6.3): planer i prawdziwe rundy.</summary>
public sealed class SyncTests : IDisposable
{
    private readonly string _root = Directory.CreateTempSubdirectory("ferry-sync-").FullName;
    private readonly TestHost _hostA = new(), _hostB = new();
    private FerryNode _a = null!, _b = null!;
    private SyncFolder _folderA = null!, _folderB = null!;

    [Fact]
    public void SkippedPathsAreNotTouchedAndStayInBase()
    {
        var @base = new Dictionary<string, string> { ["a.txt"] = "1", ["b.txt"] = "2", ["dir/c.txt"] = "3" };
        var local = new Dictionary<string, string> { ["a.txt"] = "1" };
        var skipped = new HashSet<string> { "b.txt", "dir/" };
        Assert.Empty(SyncPlanner.WithoutSkipped(SyncPlanner.Plan(local, @base, @base), skipped));
        Assert.Equal(@base, SyncPlanner.Base(local, @base, @base, skipped));
        Assert.Equal([new SyncAction(SyncKind.DeleteRemote, "b.txt"), new SyncAction(SyncKind.DeleteRemote, "dir/c.txt")],
            SyncPlanner.WithoutSkipped(SyncPlanner.Plan(local, @base, @base), new HashSet<string>()));
    }

    [Fact]
    public void VanishedFolderRestoresInsteadOfDeleting()
    {
        var @base = Enumerable.Range(0, 6).ToDictionary(i => $"plik{i}.txt", i => $"h{i}");
        var empty = new Dictionary<string, string>();
        var mine = SyncPlanner.ProtectVanishedFolder(SyncPlanner.Plan(empty, @base, @base), empty, @base, @base);
        Assert.Equal(6, mine.Count);
        Assert.All(mine, a => Assert.Equal(SyncKind.Pull, a.Kind));
        var theirs = SyncPlanner.ProtectVanishedFolder(SyncPlanner.Plan(@base, empty, @base), @base, empty, @base);
        Assert.All(theirs, a => Assert.Equal(SyncKind.Push, a.Kind));
        var some = new Dictionary<string, string>(@base);
        some.Remove("plik0.txt");
        var partial = SyncPlanner.ProtectVanishedFolder(SyncPlanner.Plan(some, @base, @base), some, @base, @base);
        Assert.Equal([new SyncAction(SyncKind.DeleteRemote, "plik0.txt")], partial);
        var small = new Dictionary<string, string> { ["a.txt"] = "1" };
        Assert.Equal([new SyncAction(SyncKind.DeleteRemote, "a.txt")], SyncPlanner.ProtectVanishedFolder(SyncPlanner.Plan(empty, small, small), empty, small, small));
    }

    [Fact]
    public void PlannerCases()
    {
        var @base = new Dictionary<string, string> { ["same"] = "1", ["delL"] = "1", ["delR"] = "1", ["chgL"] = "1", ["chgR"] = "1", ["both"] = "1" };
        var local = new Dictionary<string, string> { ["same"] = "1", ["newL"] = "x", ["delR"] = "1", ["chgL"] = "2", ["chgR"] = "1", ["both"] = "2", ["dupe"] = "9" };
        var remote = new Dictionary<string, string> { ["same"] = "1", ["newR"] = "y", ["delL"] = "1", ["chgL"] = "1", ["chgR"] = "3", ["both"] = "3", ["dupe"] = "9" };
        var plan = SyncPlanner.Plan(local, remote, @base).ToHashSet();
        Assert.Equal(new HashSet<SyncAction>
        {
            new(SyncKind.Push, "newL"), new(SyncKind.Pull, "newR"), new(SyncKind.DeleteLocal, "delR"), new(SyncKind.DeleteRemote, "delL"),
            new(SyncKind.Push, "chgL"), new(SyncKind.Pull, "chgR"), new(SyncKind.Conflict, "both"),
        }, plan);
        Assert.Equal("Dokumenty/raport (konflikt PC Ani).pdf", SyncPlanner.ConflictName("Dokumenty/raport.pdf", "PC Ani"));
    }

    private async Task<PairedPeer> Make()
    {
        _a = new FerryNode(new LocalIdentity("aaaa", "PC"), new PeerStore(Path.Combine(_root, "A")), Path.Combine(_root, "A-dl"), _hostA);
        _b = new FerryNode(new LocalIdentity("bbbb", "Mac", "mac"), new PeerStore(Path.Combine(_root, "B")), Path.Combine(_root, "B-dl"), _hostB);
        _folderA = new SyncFolder(Path.Combine(_root, "SyncA"));
        _folderB = new SyncFolder(Path.Combine(_root, "SyncB"));
        _hostA.SyncFolder = _folderA;
        _hostB.SyncFolder = _folderB;
        _a.Start(0, 1);
        _b.Start(0, 1);
        var peer = await _a.PairAsync("127.0.0.1", _b.Port);
        for (int i = 0; i < 100 && _b.Store.Get("aaaa") == null; i++) await Task.Delay(20);
        return peer;
    }

    public void Dispose()
    {
        _a?.Dispose();
        _b?.Dispose();
        try { Directory.Delete(_root, true); } catch { }
    }

    private static void Write(SyncFolder folder, string path, string text)
    {
        var full = Path.Combine(folder.Root, path);
        Directory.CreateDirectory(Path.GetDirectoryName(full)!);
        File.WriteAllText(full, text);
    }

    private static string? Read(SyncFolder folder, string path)
    {
        var full = Path.Combine(folder.Root, path);
        return File.Exists(full) ? File.ReadAllText(full) : null;
    }

    [Fact]
    public async Task RoundsAddChangeDeleteAndConflict()
    {
        var peerB = await Make();
        Write(_folderA, "pc.txt", "z PC");
        Write(_folderB, "Folder/mac.txt", "z Maca");
        var (b, report) = await _a.SyncRoundAsync(peerB, "127.0.0.1", _b.Port, _folderA, new Dictionary<string, string>());
        Assert.Equal("z Maca", Read(_folderA, "Folder/mac.txt"));
        Assert.Equal("z PC", Read(_folderB, "pc.txt"));
        Assert.Equal(2, b.Count);
        Assert.Equal(File.GetLastWriteTimeUtc(Path.Combine(_folderB.Root, "Folder", "mac.txt")),
            File.GetLastWriteTimeUtc(Path.Combine(_folderA.Root, "Folder", "mac.txt")), TimeSpan.FromMilliseconds(10));

        Write(_folderB, "pc.txt", "zmienione na Macu");
        _folderA.Delete("Folder/mac.txt");
        (b, _) = await _a.SyncRoundAsync(peerB, "127.0.0.1", _b.Port, _folderA, b);
        Assert.Equal("zmienione na Macu", Read(_folderA, "pc.txt"));
        Assert.Null(Read(_folderB, "Folder/mac.txt"));
        Assert.False(Directory.Exists(Path.Combine(_folderB.Root, "Folder")));

        Write(_folderA, "pc.txt", "wersja PC");
        Write(_folderB, "pc.txt", "wersja Maca");
        (b, report) = await _a.SyncRoundAsync(peerB, "127.0.0.1", _b.Port, _folderA, b);
        Assert.Equal(1, report.Conflicts);
        Assert.Equal("wersja Maca", Read(_folderA, "pc.txt"));
        Assert.Equal("wersja PC", Read(_folderB, "pc (konflikt PC).txt"));

        (_, report) = await _a.SyncRoundAsync(peerB, "127.0.0.1", _b.Port, _folderA, b);
        Assert.True(report.IsEmpty);
    }

    [Fact]
    public async Task DisabledOnOtherSide()
    {
        var peerB = await Make();
        _hostB.SyncFolder = null;
        var e = await Assert.ThrowsAsync<FerryException>(() => _a.SyncRoundAsync(peerB, "127.0.0.1", _b.Port, _folderA, new Dictionary<string, string>()));
        Assert.Equal("disabled", e.Code);
    }
}
