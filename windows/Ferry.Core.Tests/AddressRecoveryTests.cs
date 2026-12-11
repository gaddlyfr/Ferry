using Ferry.Core;
using Xunit;

namespace Ferry.Core.Tests;

/// <summary>Odzyskiwanie łączności po zmianie adresu (odpowiednik FerryTests/AddressRecoveryTests.swift).</summary>
public sealed class AddressRecoveryTests : IDisposable
{
    private readonly string _root = Directory.CreateTempSubdirectory("ferry-addr-").FullName;
    private readonly List<FerryNode> _nodes = [];

    public void Dispose()
    {
        foreach (var node in _nodes) node.Dispose();
        try { Directory.Delete(_root, true); } catch { }
    }

    private FerryNode Node(string id, string name, TestHost host)
    {
        var node = new FerryNode(new LocalIdentity(id, name), new PeerStore(Path.Combine(_root, id)), Path.Combine(_root, id + "-dl"), host);
        node.Start(0, 1);
        _nodes.Add(node);
        return node;
    }

    private static async Task WaitUntil(Func<bool> condition)
    {
        for (int i = 0; i < 150 && !condition(); i++) await Task.Delay(20);
    }

    private static PeerAddresses.Address A(string host, int port = 47800) => new(host, port);

    [Fact]
    public void CandidateOrder()
    {
        var book = new PeerAddresses();
        var now = DateTime.UtcNow;
        book.Note("pc", "10.0.0.5", 47800, PeerAddresses.Source.Beacon, now.AddSeconds(-3));
        book.Note("pc", "192.168.1.9", 47800, PeerAddresses.Source.Beacon, now.AddSeconds(-1));
        book.Note("pc", "100.64.0.2", 47800, PeerAddresses.Source.Success, now.AddSeconds(-50));
        var order = book.Candidates("pc", A("10.0.0.5"), A("100.64.0.9"), A("10.9.9.9"), now);
        Assert.Equal(["10.0.0.5", "100.64.0.2", "192.168.1.9", "100.64.0.9", "10.9.9.9"], order.Select(a => a.Host));
        book.NoteFailure("pc", "10.0.0.5", 47800, at: now);
        var after = book.Candidates("pc", A("10.0.0.5"), now: now);
        Assert.Equal("100.64.0.2", after[0].Host);
        Assert.Equal("10.0.0.5", after[^1].Host);
    }

    [Fact]
    public async Task ConnectFailureClassified()
    {
        // Nikt nie słucha na porcie: odmowa (Ferry zamknięty / zapora), a nie ogólny błąd.
        var port = FreePort();
        await Assert.ThrowsAsync<FerryException>(() => FrameChannel.ConnectAsync("127.0.0.1", port, TimeSpan.FromSeconds(3)));
        Assert.Equal(ConnectFailure.Refused, ConnectDiagnostics.Take("127.0.0.1", port));
        var book = new PeerAddresses();
        book.NoteFailure("pc", "127.0.0.1", port, ConnectFailure.Timeout);
        Assert.Equal(ConnectFailure.Timeout, book.FailureReason("pc"));
        book.Note("pc", "127.0.0.1", 47800, PeerAddresses.Source.Success);
        Assert.Null(book.FailureReason("pc"));
        Assert.Contains("zapora", ConnectAdvice.For(ConnectFailure.Refused));
    }

    [Fact]
    public void UnreachableUntilSuccess()
    {
        var book = new PeerAddresses();
        var now = DateTime.UtcNow;
        Assert.False(book.IsUnreachable("pc", now));
        book.NoteAllFailed("pc", now);
        Assert.True(book.IsUnreachable("pc", now.AddSeconds(1)));
        Assert.False(book.IsUnreachable("pc", now.AddSeconds(120)));
        book.Note("pc", "10.0.0.5", 47800, PeerAddresses.Source.Success, now.AddSeconds(2));
        Assert.False(book.IsUnreachable("pc", now.AddSeconds(3)));
    }

    [Fact]
    public async Task OperationRecoversFromStaleAddress()
    {
        TestHost ha = new(), hb = new();
        var a = Node("aaaa", "PC", ha);
        var b = Node("bbbb", "Mac", hb);
        var peerB = await a.PairAsync("127.0.0.1", b.Port);
        await WaitUntil(() => b.Store.Get("aaaa") != null);
        // Stary adres (nikt tam nie słucha), nowy znany tylko z rozgłoszenia — operacja i tak się udaje.
        a.Addresses.Note("bbbb", "127.0.0.1", b.Port, PeerAddresses.Source.Beacon);
        var stale = FreePort();
        await a.SendClipboardAsync("po zmianie adresu", peerB, "127.0.0.1", stale);
        await WaitUntil(() => hb.Clips.Contains("po zmianie adresu"));
        Assert.Contains("po zmianie adresu", hb.Clips);
        Assert.False(a.Addresses.IsUnreachable("bbbb"));
        Assert.Equal(b.Port, a.Addresses.Candidates("bbbb", A("127.0.0.1", stale))[0].Port);
    }

    [Fact]
    public async Task StaleAddressNowBelongsToOtherFerry()
    {
        TestHost ha = new(), hb = new(), hc = new();
        var a = Node("aaaa", "PC", ha);
        var b = Node("bbbb", "Mac", hb);
        var stranger = Node("cccc", "Obcy", hc);
        var peerB = await a.PairAsync("127.0.0.1", b.Port);
        await WaitUntil(() => b.Store.Get("aaaa") != null);
        a.Addresses.Note("bbbb", "127.0.0.1", b.Port, PeerAddresses.Source.Beacon);
        await a.SendClipboardAsync("do właściwego", peerB, "127.0.0.1", stranger.Port);
        await WaitUntil(() => hb.Clips.Contains("do właściwego"));
        Assert.Contains("do właściwego", hb.Clips);
        Assert.Empty(hc.Clips);
    }

    [Fact]
    public async Task ListenerComesBackAfterFailure()
    {
        TestHost ha = new(), hb = new();
        var a = Node("aaaa", "PC", ha);
        var b = Node("bbbb", "Mac", hb);
        var peerB = await a.PairAsync("127.0.0.1", b.Port);
        await WaitUntil(() => b.Store.Get("aaaa") != null);
        var port = b.Port;
        // Nasłuch B pada (jak po zmianie sieci) — uruchamiany ponownie na tym samym porcie.
        b.BreakListenerForTests();
        await Task.Delay(200);
        b.EnsureListening();
        var delivered = false;
        for (int i = 0; i < 40 && !delivered; i++)
        {
            await Task.Delay(150);
            try { await a.SendClipboardAsync("po awarii nasłuchu", peerB, "127.0.0.1", port); delivered = true; }
            catch (FerryException) { }
        }
        Assert.True(delivered, "B znowu przyjmuje połączenia");
        Assert.Equal(port, b.Port);
        Assert.True(b.EnsureListening());
    }

    [Fact]
    public async Task AllAddressesDeadReportsUnreachable()
    {
        TestHost ha = new(), hb = new();
        var a = Node("aaaa", "PC", ha);
        var b = Node("bbbb", "Mac", hb);
        var peerB = await a.PairAsync("127.0.0.1", b.Port);
        await WaitUntil(() => b.Store.Get("aaaa") != null);
        var port = b.Port;
        b.Dispose();
        a.Addresses.Forget("bbbb");
        var error = await Assert.ThrowsAsync<FerryException>(() => a.SendClipboardAsync("x", peerB, "127.0.0.1", port));
        Assert.True(error.Error is FerryError.Unreachable or FerryError.ConnectionClosed or FerryError.Timeout, error.Message);
        Assert.True(a.Addresses.IsUnreachable("bbbb"));
    }

    private static int FreePort()
    {
        var listener = new System.Net.Sockets.TcpListener(System.Net.IPAddress.Loopback, 0);
        listener.Start();
        var port = ((System.Net.IPEndPoint)listener.LocalEndpoint).Port;
        listener.Stop();
        return port;
    }
}
