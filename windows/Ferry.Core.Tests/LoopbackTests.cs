using System.Collections.Concurrent;
using Ferry.Core;
using Xunit;

namespace Ferry.Core.Tests;

/// <summary>Host testowy: decyzje parowania i zapis zdarzeń.</summary>
public sealed class TestHost : IFerryHost
{
    public bool AcceptPairing = true;
    public bool ClipboardEnabled = true;
    public bool FilesEnabled = true;
    public readonly ConcurrentQueue<string> Codes = new();
    public readonly ConcurrentQueue<string> Clips = new();
    public readonly ConcurrentQueue<IReadOnlyList<string>> Finished = new();

    public Task<bool> ConfirmPairingAsync(Hello peer, string code, bool incoming, CancellationToken cancelled)
    {
        Codes.Enqueue(code);
        return Task.FromResult(AcceptPairing);
    }

    public void PairingEnded(string peerId) { }
    public void Paired(PairedPeer peer) { }

    public readonly ConcurrentQueue<byte[]> Images = new();

    public bool ReceivedClipboard(ClipboardContent content, PairedPeer from)
    {
        if (!ClipboardEnabled) return false;
        if (content.Png is { } png) Images.Enqueue(png); else Clips.Enqueue(content.Text!);
        return true;
    }

    public bool AcceptsFiles => FilesEnabled;

    public SyncFolder? SyncFolder;
    public int Pokes;
    public SyncFolder? SyncFolderFor(PairedPeer peer) => SyncFolder;
    public void SyncPoked(PairedPeer peer) => Interlocked.Increment(ref Pokes);

    public RemoteAccess? Access;
    public readonly ConcurrentQueue<(RemoteKind Kind, bool Active)> Sessions = new();
    public RemoteAccess? RemoteAccessFor(PairedPeer peer) => Access;
    public void RemoteSession(PairedPeer peer, RemoteKind kind, bool active) => Sessions.Enqueue((kind, active));

    /// <summary>Decyzja o przychodzących plikach / zmianach w Sync (null = zgoda) i opóźnienie decyzji.</summary>
    public bool? ApproveFiles, ApproveSync;
    public TimeSpan DecisionDelay = TimeSpan.Zero;
    public int FileQuestions, SyncQuestions;
    public bool Allows = true;
    public readonly ConcurrentQueue<(string Peer, bool Paused, string? Reason)> Pauses = new();

    public async Task<bool> ApproveFilesAsync(int count, long bytes, PairedPeer from, TimeSpan timeout)
    {
        Interlocked.Increment(ref FileQuestions);
        if (DecisionDelay > TimeSpan.Zero) await Task.Delay(DecisionDelay);
        return ApproveFiles ?? true;
    }

    public async Task<bool> ApproveSyncChangeAsync(string path, bool deletion, PairedPeer from, TimeSpan timeout)
    {
        Interlocked.Increment(ref SyncQuestions);
        if (DecisionDelay > TimeSpan.Zero) await Task.Delay(DecisionDelay);
        return ApproveSync ?? true;
    }

    public bool AllowsSessionFrom(string peerId) => Allows;
    public void PeerPaused(string peerId, bool paused, string? reason) => Pauses.Enqueue((peerId, paused, reason));

    public void Transfer(TransferUpdate update)
    {
        if (update is { Incoming: true, Phase: TransferPhase.Finished, Paths: { } paths }) Finished.Enqueue(paths);
    }
}

public sealed class LoopbackTests : IDisposable
{
    private readonly string _root = Directory.CreateTempSubdirectory("ferry-loop-").FullName;
    private readonly TestHost _hostA = new(), _hostB = new();
    private readonly FerryNode _a, _b;

    public LoopbackTests()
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
        await WaitUntil(() => _b.Store.Get("aaaa") != null);
        return peer;
    }

    private static async Task WaitUntil(Func<bool> condition, int timeoutMs = 3000)
    {
        var end = DateTime.UtcNow.AddMilliseconds(timeoutMs);
        while (!condition())
        {
            if (DateTime.UtcNow > end) throw new TimeoutException("Nie doczekano się");
            await Task.Delay(20);
        }
    }

    [Fact]
    public async Task PairingStoresSameKeyOnBothSides()
    {
        var peerB = await PairAB();
        Assert.Equal("bbbb", peerB.Id);
        Assert.Equal("mac", peerB.Platform);
        Assert.Equal(peerB.Key, _b.Store.Get("aaaa")!.Key);
        Assert.Equal(_hostA.Codes.ToArray(), _hostB.Codes.ToArray());
    }

    [Fact]
    public async Task IdentifyRecognizesPairedDeviceByAddress()
    {
        Assert.Null(await _a.IdentifyAsync("127.0.0.1", _b.Port)); // jeszcze niesparowane
        await PairAB();
        var who = await _a.IdentifyAsync("127.0.0.1", _b.Port);
        Assert.Equal("bbbb", who?.Id);
        Assert.Null(await _a.IdentifyAsync("127.0.0.1", 1)); // nikt nie słucha
        // Po „pingu” serwer dalej działa normalnie.
        await _a.SendClipboardAsync("po pingu", who!, "127.0.0.1", _b.Port);
        Assert.Contains("po pingu", _hostB.Clips);
    }

    [Fact]
    public void ManualAddressSurvivesTouchAndCanBeCleared()
    {
        var store = new PeerStore(Path.Combine(_root, "S"));
        store.Save(new PairedPeer("cccc", "PC", "windows", new byte[32]) { LastHost = "192.168.1.5" });
        store.SetManual("cccc", "100.64.0.7", 47800);
        store.Touch("cccc", null, "192.168.1.9", 47801);
        var again = new PeerStore(Path.Combine(_root, "S")).Get("cccc")!;
        Assert.Equal(("100.64.0.7", (int?)47800), (again.ManualHost, again.ManualPort));
        Assert.Equal("192.168.1.9", again.LastHost);
        store.SetManual("cccc", null, null);
        Assert.Null(store.Get("cccc")!.ManualHost);
    }

    /// <summary>Uzgadnianie przerwane po zarezerwowaniu parowania (zły klucz) nie blokuje kolejnych parowań.</summary>
    [Fact]
    public async Task BrokenPairingHelloDoesNotBlockPairing()
    {
        for (int i = 0; i < 3; i++)
        {
            using var client = new System.Net.Sockets.TcpClient();
            await client.ConnectAsync("127.0.0.1", _b.Port);
            var stream = client.GetStream();
            var badKey = new byte[65];
            badKey[0] = 4; // poprawna długość, ale to nie jest punkt na krzywej
            var hello = new System.Text.Json.Nodes.JsonObject
            {
                ["t"] = "hello", ["v"] = 1, ["id"] = "zzzz", ["name"] = "Zły", ["platform"] = "windows", ["mode"] = "pair",
                ["key"] = Convert.ToBase64String(badKey), ["nonce"] = Convert.ToBase64String(new byte[32]),
            };
            var body = System.Text.Encoding.UTF8.GetBytes(hello.ToJsonString());
            var frame = new byte[4 + body.Length];
            System.Buffers.Binary.BinaryPrimitives.WriteUInt32BigEndian(frame, (uint)body.Length);
            body.CopyTo(frame, 4);
            await stream.WriteAsync(frame);
            var buffer = new byte[256];
            try { while (await stream.ReadAsync(buffer) > 0) { } } catch (IOException) { }
        }
        var peer = await PairAB();
        Assert.Equal("bbbb", peer.Id);
    }

    [Fact]
    public async Task DeclinedPairingStoresNothing()
    {
        _hostB.AcceptPairing = false;
        var e = await Assert.ThrowsAsync<FerryException>(() => _a.PairAsync("127.0.0.1", _b.Port));
        Assert.Equal(FerryError.Declined, e.Error);
        Assert.Null(_a.Store.Get("bbbb"));
        Assert.Null(_b.Store.Get("aaaa"));
    }

    [Fact]
    public async Task ClipboardBothWays()
    {
        var peerB = await PairAB();
        await _a.SendClipboardAsync("Zażółć gęślą jaźń 🚀", peerB, "127.0.0.1", _b.Port);
        Assert.Equal(["Zażółć gęślą jaźń 🚀"], _hostB.Clips.ToArray());
        await _b.SendClipboardAsync("z powrotem", _b.Store.Get("aaaa")!, "127.0.0.1", _a.Port);
        Assert.Equal(["z powrotem"], _hostA.Clips.ToArray());

        _hostB.ClipboardEnabled = false;
        var e = await Assert.ThrowsAsync<FerryException>(() => _a.SendClipboardAsync("x", peerB, "127.0.0.1", _b.Port));
        Assert.Equal("disabled", e.Code);
    }

    [Fact]
    public async Task FilesAndFoldersWithNameConflicts()
    {
        var peerB = await PairAB();
        var src = Path.Combine(_root, "src");
        var folder = Path.Combine(src, "Projekt");
        Directory.CreateDirectory(Path.Combine(folder, "pod"));
        var big = Enumerable.Range(0, 700 * 1024).Select(i => (byte)(i % 251)).ToArray();
        File.WriteAllBytes(Path.Combine(src, "duży.bin"), big);
        File.WriteAllText(Path.Combine(folder, "a.txt"), "a");
        File.WriteAllText(Path.Combine(folder, "pod", "b.txt"), "b");
        File.WriteAllBytes(Path.Combine(folder, "pusty.txt"), []);

        await _a.SendFilesAsync([Path.Combine(src, "duży.bin"), folder], peerB, "127.0.0.1", _b.Port);
        await WaitUntil(() => !_hostB.Finished.IsEmpty);
        var dl = Path.Combine(_root, "B-dl");
        Assert.Equal(big, File.ReadAllBytes(Path.Combine(dl, "duży.bin")));
        Assert.Equal("b", File.ReadAllText(Path.Combine(dl, "Projekt", "pod", "b.txt")));
        Assert.Empty(File.ReadAllBytes(Path.Combine(dl, "Projekt", "pusty.txt")));
        Assert.Equal(["duży.bin", "Projekt"], _hostB.Finished.First().Select(Path.GetFileName));

        await _a.SendFilesAsync([Path.Combine(src, "duży.bin"), folder], peerB, "127.0.0.1", _b.Port);
        Assert.True(File.Exists(Path.Combine(dl, "duży (1).bin")));
        Assert.True(File.Exists(Path.Combine(dl, "Projekt (1)", "pod", "b.txt")));
        Assert.Empty(Directory.GetFiles(dl, "*.part"));
    }

    [Fact]
    public async Task FilesRefusedWhenDisabled()
    {
        var peerB = await PairAB();
        _hostB.FilesEnabled = false;
        var file = Path.Combine(_root, "x.txt");
        File.WriteAllText(file, "x");
        var e = await Assert.ThrowsAsync<FerryException>(() => _a.SendFilesAsync([file], peerB, "127.0.0.1", _b.Port));
        Assert.Equal("disabled", e.Code);
    }

    [Fact]
    public async Task ForgottenDeviceReportsUnknown()
    {
        var peerB = await PairAB();
        _b.Store.Remove("aaaa");
        var e = await Assert.ThrowsAsync<FerryException>(() => _a.SendClipboardAsync("x", peerB, "127.0.0.1", _b.Port));
        Assert.Equal(FerryError.UnknownDevice, e.Error);
    }

    [Fact]
    public async Task WrongKeyIsRejected()
    {
        var peerB = await PairAB() with { Key = Enumerable.Repeat((byte)7, 32).ToArray() };
        var e = await Assert.ThrowsAsync<FerryException>(() => _a.SendClipboardAsync("x", peerB, "127.0.0.1", _b.Port));
        Assert.Equal(FerryError.UnknownDevice, e.Error);
        Assert.Empty(_hostB.Clips);
    }

    [Fact]
    public async Task UnreachableHost()
    {
        var peer = new PairedPeer("x", "x", "mac", new byte[32]);
        var e = await Assert.ThrowsAsync<FerryException>(() => _a.SendClipboardAsync("x", peer, "127.0.0.1", 9));
        Assert.Equal(FerryError.Unreachable, e.Error);
    }
}

public sealed class StatusTests : IDisposable
{
    private readonly string _root = Directory.CreateTempSubdirectory("ferry-status-").FullName;
    private readonly FerryNode _a, _b;

    public StatusTests()
    {
        _a = new FerryNode(new LocalIdentity("aaaa", "PC A"), new PeerStore(Path.Combine(_root, "A")), Path.Combine(_root, "A-dl"), new TestHost());
        _b = new FerryNode(new LocalIdentity("bbbb", "PC B"), new PeerStore(Path.Combine(_root, "B")), Path.Combine(_root, "B-dl"), new TestHost());
        _a.Start(0, 1);
        _b.Start(0, 1);
    }

    public void Dispose()
    {
        _a.Dispose();
        _b.Dispose();
        try { Directory.Delete(_root, true); } catch { }
    }

    [Fact]
    public async Task StatusRoundTripsAndDisabledIsReported()
    {
        var peer = await _a.PairAsync("127.0.0.1", _b.Port);
        for (int i = 0; i < 100 && _b.Store.Get("aaaa") == null; i++) await Task.Delay(20);
        var e = await Assert.ThrowsAsync<FerryException>(() => _a.GetStatusAsync(peer, "127.0.0.1", _b.Port));
        Assert.Equal("disabled", e.Code);
        _b.StatusProvider = () => new PeerStatus(0.42, true, 0.125, 0.5, 100_000, 500_000, 3600);
        var status = await _a.GetStatusAsync(peer, "127.0.0.1", _b.Port);
        Assert.Equal(new PeerStatus(0.42, true, 0.125, 0.5, 100_000, 500_000, 3600), status);
        _b.StatusProvider = () => new PeerStatus(null, false, 0, 0, 0, 0, 0);
        Assert.Null((await _a.GetStatusAsync(peer, "127.0.0.1", _b.Port)).Battery);
    }
}

public sealed class ClipGetTests : IDisposable
{
    private readonly string _root = Directory.CreateTempSubdirectory("ferry-clipget-").FullName;
    private readonly FerryNode _a, _b;

    public ClipGetTests()
    {
        _a = new FerryNode(new LocalIdentity("aaaa", "PC A"), new PeerStore(Path.Combine(_root, "A")), Path.Combine(_root, "A-dl"), new TestHost());
        _b = new FerryNode(new LocalIdentity("bbbb", "PC B"), new PeerStore(Path.Combine(_root, "B")), Path.Combine(_root, "B-dl"), new TestHost());
        _a.Start(0, 1);
        _b.Start(0, 1);
    }

    public void Dispose()
    {
        _a.Dispose();
        _b.Dispose();
        try { Directory.Delete(_root, true); } catch { }
    }

    [Fact]
    public async Task PullsTextAndImageAndReportsEmptyOrDisabled()
    {
        var peer = await _a.PairAsync("127.0.0.1", _b.Port);
        for (int i = 0; i < 100 && _b.Store.Get("aaaa") == null; i++) await Task.Delay(20);
        var e = await Assert.ThrowsAsync<FerryException>(() => _a.GetClipboardAsync(peer, "127.0.0.1", _b.Port));
        Assert.Equal("disabled", e.Code);
        ClipboardContent? current = null;
        _b.ClipboardProvider = () => current;
        e = await Assert.ThrowsAsync<FerryException>(() => _a.GetClipboardAsync(peer, "127.0.0.1", _b.Port));
        Assert.Equal("empty", e.Code);
        current = ClipboardContent.FromText("zażółć gęślą jaźń");
        Assert.Equal("zażółć gęślą jaźń", (await _a.GetClipboardAsync(peer, "127.0.0.1", _b.Port)).Text);
        var png = new byte[600_000]; // więcej niż jeden kawałek
        Random.Shared.NextBytes(png);
        current = ClipboardContent.FromImage(png);
        Assert.Equal(png, (await _a.GetClipboardAsync(peer, "127.0.0.1", _b.Port)).Png);
    }
}

public sealed class GuestTests : IDisposable
{
    private readonly string _root = Directory.CreateTempSubdirectory("ferry-guest-").FullName;
    private readonly TestHost _hostB = new();
    private readonly FerryNode _a, _b;

    public GuestTests()
    {
        _a = new FerryNode(new LocalIdentity("aaaa", "Telefon Oli"), new PeerStore(Path.Combine(_root, "A")), Path.Combine(_root, "A-dl"), new TestHost());
        _b = new FerryNode(new LocalIdentity("bbbb", "PC"), new PeerStore(Path.Combine(_root, "B")), Path.Combine(_root, "B-dl"), _hostB);
        _a.Start(0, 1);
        _b.Start(0, 1);
    }

    public void Dispose()
    {
        _a.Dispose();
        _b.Dispose();
        try { Directory.Delete(_root, true); } catch { }
    }

    [Fact]
    public async Task GuestCanSendFilesOnlyWhileGuestModeIsOn()
    {
        var file = Path.Combine(_root, "notatka.txt");
        File.WriteAllText(file, "od gościa");
        var guest = GuestPeer.For("bbbb", "PC", "windows");
        _hostB.FilesEnabled = false; // tryb gościa działa niezależnie od „Odbieraj pliki”
        var off = await Assert.ThrowsAsync<FerryException>(() => _a.SendFilesAsync([file], guest, "127.0.0.1", _b.Port));
        Assert.Equal("guest-off", off.Code);
        _b.GuestAllowed = () => true;
        await _a.SendFilesAsync([file], guest, "127.0.0.1", _b.Port);
        Assert.Equal("od gościa", File.ReadAllText(Path.Combine(_root, "B-dl", "notatka.txt")));
        Assert.Null(_b.Store.Get("aaaa")); // gość nie zostaje sparowany
        // Gość nie może nic poza plikami.
        var clip = await Assert.ThrowsAsync<FerryException>(() => _a.SendClipboardAsync("x", guest, "127.0.0.1", _b.Port));
        Assert.Equal("not-paired", clip.Code);
        Assert.Empty(_hostB.Clips);
    }

    [Fact]
    public void BeaconCarriesGuestFlagOnlyWhenOn()
    {
        var identity = new LocalIdentity("aaaa", "PC");
        Assert.DoesNotContain("guest", System.Text.Encoding.UTF8.GetString(Beacon.Payload(identity, 47800)));
        var beacon = Beacon.Parse(Beacon.Payload(identity, 47800, guest: true), "192.168.1.2")!;
        Assert.True(beacon.Guest);
        Assert.False(Beacon.Parse(Beacon.Payload(identity, 47800), "192.168.1.2")!.Guest);
    }
}
