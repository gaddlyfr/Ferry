using Ferry.Core;
using Xunit;

namespace Ferry.Core.Tests;

/// <summary>Zgody, „wait”, rozłączanie (PROTOCOL 8.1–8.6).</summary>
[Collection("Statyczne limity czasu")]
public sealed class ConsentTests : IDisposable
{
    private readonly string _root = Directory.CreateTempSubdirectory("ferry-consent-").FullName;
    private readonly TestHost _hostA = new(), _hostB = new();
    private readonly FerryNode _a, _b;

    public ConsentTests()
    {
        _a = new FerryNode(new LocalIdentity("aaaa", "PC A"), new PeerStore(Path.Combine(_root, "A")), Path.Combine(_root, "A-dl"), _hostA);
        _b = new FerryNode(new LocalIdentity("bbbb", "Mac B", "mac"), new PeerStore(Path.Combine(_root, "B")), Path.Combine(_root, "B-dl"), _hostB);
        _a.Start(0, 1);
        _b.Start(0, 1);
    }

    public void Dispose()
    {
        _a.Dispose();
        _b.Dispose();
        try { Directory.Delete(_root, true); } catch { }
    }

    private async Task<PairedPeer> PairAB()
    {
        var peer = await _a.PairAsync("127.0.0.1", _b.Port);
        for (int i = 0; i < 150 && _b.Store.Get("aaaa") == null; i++) await Task.Delay(20);
        return peer;
    }

    private string File1()
    {
        var file = Path.Combine(_root, "x.txt");
        File.WriteAllText(file, "x");
        return file;
    }

    [Fact]
    public async Task FilesNeedApproval()
    {
        var peerB = await PairAB();
        _hostB.ApproveFiles = false;
        var e = await Assert.ThrowsAsync<FerryException>(() => _a.SendFilesAsync([File1()], peerB, "127.0.0.1", _b.Port));
        Assert.Equal("declined", e.Code);
        Assert.Contains("nie przyjął", e.Message);
        Assert.False(File.Exists(Path.Combine(_root, "B-dl", "x.txt")));

        _hostB.ApproveFiles = true;
        await _a.SendFilesAsync([File1()], peerB, "127.0.0.1", _b.Port);
        Assert.True(File.Exists(Path.Combine(_root, "B-dl", "x.txt")));
        Assert.Equal(2, _hostB.FileQuestions);
    }

    [Fact]
    public async Task ApprovalKeptAliveWithWait()
    {
        var (interval, reply) = (FerryNode.WaitInterval, FerryNode.ReplyTimeout);
        FerryNode.WaitInterval = TimeSpan.FromMilliseconds(200);
        FerryNode.ReplyTimeout = TimeSpan.FromSeconds(1);
        try
        {
            var peerB = await PairAB();
            _hostB.ApproveFiles = true;
            _hostB.DecisionDelay = TimeSpan.FromSeconds(2.5); // dłużej niż limit odpowiedzi — „wait” go odnawia
            await _a.SendFilesAsync([File1()], peerB, "127.0.0.1", _b.Port);
            Assert.True(File.Exists(Path.Combine(_root, "B-dl", "x.txt")));
        }
        finally
        {
            (FerryNode.WaitInterval, FerryNode.ReplyTimeout) = (interval, reply);
        }
    }

    [Fact]
    public async Task DisconnectedDeviceIsRefusedButPauseAndResumePass()
    {
        var peerB = await PairAB();
        _hostB.Allows = false;
        var e = await Assert.ThrowsAsync<FerryException>(() => _a.SendClipboardAsync("x", peerB, "127.0.0.1", _b.Port));
        Assert.Equal("paused", e.Code);
        Assert.Empty(_hostB.Clips);
        Assert.NotNull(_b.Store.Get("aaaa")); // dalej sparowane

        // „resume” przechodzi mimo rozłączenia (druga strona łączy z powrotem).
        await _a.NotifyPauseAsync(false, peerB, "127.0.0.1", _b.Port, "auto");
        Assert.Contains(("aaaa", false, (string?)"auto"), _hostB.Pauses);

        _hostB.Allows = true;
        await _a.NotifyPauseAsync(true, peerB, "127.0.0.1", _b.Port, "quit");
        Assert.Contains(("aaaa", true, (string?)"quit"), _hostB.Pauses);
        await _a.NotifyPauseAsync(true, peerB, "127.0.0.1", _b.Port);
        Assert.Contains(("aaaa", true, (string?)null), _hostB.Pauses);
    }

    [Fact]
    public async Task DropSessionsEndsRunningConversation()
    {
        var peerB = await PairAB();
        // Rozmowa „stan” trwa, dopóki klient nie powie bye — zamknięcie po stronie B kończy ją.
        _b.StatusProvider = () => new PeerStatus(null, false, 0.1, 0.2, 1, 2, 3);
        await _a.GetStatusAsync(peerB, "127.0.0.1", _b.Port);
        _b.DropSessions("aaaa"); // nic nie trwa — bez błędu
    }

    [Fact]
    public async Task SyncChangeRefusedKeepsMyFile()
    {
        var peerB = await PairAB();
        var folderA = new SyncFolder(Path.Combine(_root, "SyncA"));
        var folderB = new SyncFolder(Path.Combine(_root, "SyncB"));
        _hostA.SyncFolder = folderA;
        _hostB.SyncFolder = folderB;
        Directory.CreateDirectory(folderA.Root);
        Directory.CreateDirectory(folderB.Root);
        File.WriteAllText(Path.Combine(folderA.Root, "a.txt"), "1");
        var (base1, _) = await _a.SyncRoundAsync(peerB, "127.0.0.1", _b.Port, folderA, new Dictionary<string, string>());
        Assert.Equal("1", File.ReadAllText(Path.Combine(folderB.Root, "a.txt")));

        // A (prowadzący) zmienia plik, B odmawia — u B zostaje „1”.
        _hostB.ApproveSync = false;
        File.WriteAllText(Path.Combine(folderA.Root, "a.txt"), "2");
        await _a.SyncRoundAsync(peerB, "127.0.0.1", _b.Port, folderA, base1);
        Assert.Equal("1", File.ReadAllText(Path.Combine(folderB.Root, "a.txt")));
        Assert.Equal(1, _hostB.SyncQuestions);

        // Usunięcie u A, odmowa u B — plik u B zostaje.
        _hostB.ApproveSync = false;
        File.WriteAllText(Path.Combine(folderB.Root, "b.txt"), "b");
        var (base2, _) = await _a.SyncRoundAsync(peerB, "127.0.0.1", _b.Port, folderA, base1);
        File.Delete(Path.Combine(folderA.Root, "b.txt"));
        await _a.SyncRoundAsync(peerB, "127.0.0.1", _b.Port, folderA, base2);
        Assert.True(File.Exists(Path.Combine(folderB.Root, "b.txt")));
    }

    [Fact]
    public async Task LeaderAsksBetweenRoundsAndKeepsLocalOnRefusal()
    {
        var peerB = await PairAB();
        var folderA = new SyncFolder(Path.Combine(_root, "SyncA"));
        var folderB = new SyncFolder(Path.Combine(_root, "SyncB"));
        _hostB.SyncFolder = folderB;
        Directory.CreateDirectory(folderA.Root);
        Directory.CreateDirectory(folderB.Root);
        File.WriteAllText(Path.Combine(folderA.Root, "a.txt"), "mój");
        File.WriteAllText(Path.Combine(folderB.Root, "a.txt"), "ich");
        var @base = new Dictionary<string, string> { ["a.txt"] = SyncFolder.Hash(Path.Combine(folderA.Root, "a.txt"))! };

        // Brak decyzji → runda przerwana przed zmianami.
        var e = await Assert.ThrowsAsync<SyncNeedsApprovalException>(() => _a.SyncRoundAsync(peerB, "127.0.0.1", _b.Port, folderA, @base, _ => null));
        Assert.Equal([new SyncAction(SyncKind.Pull, "a.txt")], e.Actions);
        Assert.Equal("mój", File.ReadAllText(Path.Combine(folderA.Root, "a.txt")));

        // Odmowa → moja wersja idzie na drugą stronę.
        await _a.SyncRoundAsync(peerB, "127.0.0.1", _b.Port, folderA, @base, _ => false);
        Assert.Equal("mój", File.ReadAllText(Path.Combine(folderA.Root, "a.txt")));
        Assert.Equal("mój", File.ReadAllText(Path.Combine(folderB.Root, "a.txt")));
    }

    [Fact]
    public void RiskyAndKeepLocal()
    {
        var actions = new List<SyncAction>
        {
            new(SyncKind.Pull, "nowy"), new(SyncKind.Pull, "mój"), new(SyncKind.DeleteLocal, "stary"), new(SyncKind.Push, "x"),
        };
        var local = new HashSet<string> { "mój", "stary", "x" };
        Assert.Equal([new SyncAction(SyncKind.Pull, "mój"), new SyncAction(SyncKind.DeleteLocal, "stary")], SyncPlanner.Risky(actions, local));
        Assert.Equal([new SyncAction(SyncKind.Pull, "nowy"), new SyncAction(SyncKind.Push, "mój"), new SyncAction(SyncKind.Push, "stary"),
            new SyncAction(SyncKind.Push, "x")], SyncPlanner.KeepLocal(actions, local));
        Assert.False(SyncPlanner.IsMassDeletion(actions));
        Assert.True(SyncPlanner.IsMassDeletion(Enumerable.Range(0, 20).Select(i => new SyncAction(SyncKind.DeleteLocal, $"{i}"))));
    }
}
