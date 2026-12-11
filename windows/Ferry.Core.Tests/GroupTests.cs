using System.Collections.Concurrent;
using System.Text;
using Ferry.Core;
using Xunit;

namespace Ferry.Core.Tests;

/// <summary>Host z grupami (PROTOCOL 9).</summary>
public sealed class GroupHost : IFerryHost
{
    public readonly TestHost Base = new();
    public readonly ConcurrentQueue<(string Group, string Peer, bool Incoming)> Joined = new();
    public readonly ConcurrentQueue<(string Group, bool Locked)> Failed = new();
    public readonly ConcurrentQueue<(string Peer, string Group)> Left = new();
    public readonly ConcurrentQueue<(string Peer, string Group, bool On)> Streams = new();
    public readonly ConcurrentQueue<TransferUpdate> Updates = new();
    public readonly Dictionary<string, SyncFolder> GroupFolders = new();

    public Task<bool> ConfirmPairingAsync(Hello peer, string code, bool incoming, CancellationToken cancelled) => Base.ConfirmPairingAsync(peer, code, incoming, cancelled);
    public void PairingEnded(string peerId) { }
    public void Paired(PairedPeer peer) { }
    public bool ReceivedClipboard(ClipboardContent content, PairedPeer from) => Base.ReceivedClipboard(content, from);
    public bool AcceptsFiles => true;
    public SyncFolder? SyncFolderFor(PairedPeer peer) => Base.SyncFolder;
    public void SyncPoked(PairedPeer peer) { }
    public RemoteAccess? RemoteAccessFor(PairedPeer peer) => null;
    public void RemoteSession(PairedPeer peer, RemoteKind kind, bool active) { }
    public void Transfer(TransferUpdate update) => Updates.Enqueue(update);
    public void JoinedGroup(string group, PairedPeer peer, bool incoming) => Joined.Enqueue((group, peer.Id, incoming));
    public void GroupPinFailed(string group, bool locked) => Failed.Enqueue((group, locked));
    public void PeerLeftGroup(string peerId, string group) => Left.Enqueue((peerId, group));
    public SyncFolder? GroupSyncFolderFor(string group, PairedPeer peer) =>
        peer.GroupIds.Contains(group) && GroupFolders.TryGetValue(group, out var f) ? f : null;
    public void GroupStream(string peerId, string group, bool on) => Streams.Enqueue((peerId, group, on));
}

public sealed class GroupTests : IDisposable
{
    private const string Gid = "8c0f6a52-0000-4000-8000-000000000001";
    private readonly string _root = Directory.CreateTempSubdirectory("ferry-group-").FullName;
    private readonly GroupHost _hostA = new(), _hostB = new();
    private readonly FerryNode _a, _b;

    public GroupTests()
    {
        _a = new FerryNode(new LocalIdentity("aaaa", "PC A"), new PeerStore(Path.Combine(_root, "A")), Path.Combine(_root, "A-dl"), _hostA)
            { Groups = new GroupStore(Path.Combine(_root, "A")) };
        _b = new FerryNode(new LocalIdentity("bbbb", "Mac B", "mac"), new PeerStore(Path.Combine(_root, "B")), Path.Combine(_root, "B-dl"), _hostB)
            { Groups = new GroupStore(Path.Combine(_root, "B")) };
        _a.Start(0, 1);
        _b.Start(0, 1);
        _b.Groups!.Save(new FerryGroup(Gid, "Biuro", "246810"));
    }

    public void Dispose()
    {
        _a.Dispose();
        _b.Dispose();
        try { Directory.Delete(_root, true); } catch { }
    }

    private static async Task WaitUntil(Func<bool> condition)
    {
        for (int i = 0; i < 150 && !condition(); i++) await Task.Delay(20);
        Assert.True(condition());
    }

    [Fact]
    public async Task JoinWithPinPairsBothSidesWithSameKey()
    {
        var join = await _a.JoinGroupAsync(Gid, "246810", "127.0.0.1", _b.Port);
        Assert.Equal("Biuro", join.GroupName);
        Assert.Equal("bbbb", join.Peer.Id);
        await WaitUntil(() => _b.Store.Get("aaaa") != null);
        var onB = _b.Store.Get("aaaa")!;
        Assert.Equal(join.Peer.Key, onB.Key);
        Assert.Equal([Gid], onB.GroupIds);
        Assert.True(onB.ViaGroup);
        Assert.Contains((Gid, "aaaa", true), _hostB.Joined);
        // Dalej zwykłe połączenie sparowane.
        await _a.SendClipboardAsync("z grupy", join.Peer, "127.0.0.1", _b.Port);
        Assert.Contains("z grupy", _hostB.Base.Clips);
    }

    [Fact]
    public async Task WrongPinFailsAndLocksAfterTen()
    {
        _a.Groups!.Save(new FerryGroup(Gid, "Biuro", "111111"));
        var e = await Assert.ThrowsAsync<FerryException>(() => _a.JoinGroupAsync(Gid, "111111", "127.0.0.1", _b.Port));
        Assert.Equal("pin", e.Code);
        Assert.Null(_a.Store.Get("bbbb"));
        await WaitUntil(() => _b.Groups!.Get(Gid)!.Failures == 1);
        Assert.Equal(1, _a.Groups!.Get(Gid)!.Failures);

        for (int i = 1; i < FerryGroup.MaxFailures; i++)
            await Assert.ThrowsAsync<FerryException>(() => _a.JoinGroupAsync(Gid, "111111", "127.0.0.1", _b.Port));
        await WaitUntil(() => _b.Groups!.Get(Gid)!.Locked);
        var locked = await Assert.ThrowsAsync<FerryException>(() => _a.JoinGroupAsync(Gid, "246810", "127.0.0.1", _b.Port));
        Assert.Equal("group-locked", locked.Code);
        _b.Groups!.Unlock(Gid);
        await _a.JoinGroupAsync(Gid, "246810", "127.0.0.1", _b.Port);
    }

    [Fact]
    public async Task UnknownGroupIsRefused()
    {
        var e = await Assert.ThrowsAsync<FerryException>(() => _a.JoinGroupAsync("inna", "246810", "127.0.0.1", _b.Port));
        Assert.Equal("no-group", e.Code);
    }

    [Fact]
    public async Task LeaveStreamAndGroupTransfer()
    {
        _a.Groups!.Save(new FerryGroup(Gid, "Biuro", "246810"));
        var join = await _a.JoinGroupAsync(Gid, "246810", "127.0.0.1", _b.Port);
        var file = Path.Combine(_root, "g.txt");
        File.WriteAllText(file, "g");
        await _a.SendFilesAsync([file], join.Peer, "127.0.0.1", _b.Port, group: Gid);
        await WaitUntil(() => _hostB.Updates.Any(u => u is { Incoming: true, Phase: TransferPhase.Finished, GroupId: Gid }));
        Assert.Contains(_hostA.Updates, u => u is { Incoming: false, Phase: TransferPhase.Finished, GroupId: Gid });

        await _a.NotifyGroupStreamAsync(Gid, true, join.Peer, "127.0.0.1", _b.Port);
        Assert.Contains(("aaaa", Gid, true), _hostB.Streams);
        await _a.NotifyGroupLeaveAsync(Gid, join.Peer, "127.0.0.1", _b.Port);
        Assert.Contains(("aaaa", Gid), _hostB.Left);
    }

    [Fact]
    public async Task GroupFolderSyncsOnlyForMembers()
    {
        var folderA = new SyncFolder(Path.Combine(_root, "GA"));
        var folderB = new SyncFolder(Path.Combine(_root, "GB"));
        Directory.CreateDirectory(folderA.Root);
        _hostB.GroupFolders[Gid] = folderB;
        File.WriteAllText(Path.Combine(folderA.Root, "wspólny.txt"), "w");

        var join = await _a.JoinGroupAsync(Gid, "246810", "127.0.0.1", _b.Port);
        await _a.SyncRoundAsync(join.Peer, "127.0.0.1", _b.Port, folderA, new Dictionary<string, string>(), group: Gid);
        Assert.Equal("w", File.ReadAllText(Path.Combine(folderB.Root, "wspólny.txt")));

        // Komputer spoza grupy (sparowany kodem) dostaje „disabled”.
        _b.Store.Save(_b.Store.Get("aaaa")! with { Groups = null });
        var e = await Assert.ThrowsAsync<FerryException>(() =>
            _a.SyncRoundAsync(join.Peer, "127.0.0.1", _b.Port, folderA, new Dictionary<string, string>(), group: Gid));
        Assert.Equal("disabled", e.Code);
    }

    [Fact]
    public void BeaconCarriesGroupsWithinLimit()
    {
        var identity = new LocalIdentity("aaaa", "PC");
        var groups = Enumerable.Range(0, 12).Select(i => new AdvertisedGroup($"{i:D8}-0000-4000-8000-000000000000", new string('ż', 40))).ToList();
        var payload = Beacon.Payload(identity, 47800, false, groups);
        Assert.True(payload.Length <= Beacon.MaxPayload);
        var beacon = Beacon.Parse(payload, "1.2.3.4")!;
        Assert.InRange(beacon.Groups.Count, 1, Beacon.MaxGroups);
        Assert.Equal(groups[0], beacon.Groups[0]);
        Assert.Empty(Beacon.Parse(Beacon.Payload(identity, 47800), "1.2.3.4")!.Groups);
        Assert.DoesNotContain("groups", Encoding.UTF8.GetString(Beacon.Payload(identity, 47800)));
    }
}
