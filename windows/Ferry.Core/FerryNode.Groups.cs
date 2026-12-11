using System.Text.Json.Nodes;

namespace Ferry.Core;

/// <summary>Wynik dołączenia: sparowany komputer i nazwa grupy u niego.</summary>
public sealed record GroupJoin(PairedPeer Peer, string GroupName);

/// <summary>Grupy połączeń (PROTOCOL 9): dołączenie PIN-em = sparowanie bez porównywania kodów.</summary>
public sealed partial class FerryNode
{
    /// <summary>Grupy tego komputera; null = grupy wyłączone (np. testy bez grup).</summary>
    public GroupStore? Groups { get; set; }
    public const int MaxGroupJoins = 2;
    private int _groupJoins;

    /// <summary>Czy wolno teraz przyjąć dołączenie do grupy: null albo kod błędu. Rezerwuje miejsce.</summary>
    private string? ReserveGroupJoin(string id)
    {
        if (Groups?.Get(id) is not { } group) return "no-group";
        if (group.Locked) return "group-locked";
        if (Interlocked.Increment(ref _groupJoins) > MaxGroupJoins)
        {
            Interlocked.Decrement(ref _groupJoins);
            return "busy";
        }
        return null;
    }

    private void ReleaseGroupJoin() => Interlocked.Decrement(ref _groupJoins);

    /// <summary>Dołącza do grupy przez komputer pod adresem (PIN wpisany albo zapisany w grupie).</summary>
    public async Task<GroupJoin> JoinGroupAsync(string groupId, string pin, string remoteHost, int port)
    {
        using var channel = await FrameChannel.ConnectAsync(remoteHost, port);
        channel.SetTimeout(TimeSpan.FromSeconds(15));
        var session = await Handshake.ClientGroupAsync(channel, Identity, groupId);
        return await RunGroupJoinAsync(session, groupId, pin, remoteHost, port);
    }

    /// <summary>Obie strony: wymiana group-y, potwierdzenia group-ok, zapis klucza. pin = null → serwer (PIN z jego grupy).</summary>
    private async Task<GroupJoin> RunGroupJoinAsync(Session session, string groupId, string? pin, string? remoteHost, int? remotePort)
    {
        var client = pin != null;
        var channel = session.Channel;
        channel.Frames.SetTimeout(TimeSpan.FromSeconds(15));
        var stored = Groups?.Get(groupId);
        pin ??= stored?.Pin ?? throw new FerryException(FerryError.Remote, "no-group");
        var generator = GroupCrypto.Generator(pin, groupId, session.Sid) ?? throw new FerryException(FerryError.Protocol, "PIN");
        using var secret = GroupCrypto.NewSecret();
        var mine = GroupCrypto.Share(secret, generator);

        byte[] theirs;
        if (client)
        {
            await channel.SendAsync(new JsonObject { ["t"] = "group-y", ["y"] = Convert.ToBase64String(mine) });
            theirs = await ReceiveYAsync(channel);
        }
        else
        {
            theirs = await ReceiveYAsync(channel);
            await channel.SendAsync(new JsonObject { ["t"] = "group-y", ["y"] = Convert.ToBase64String(mine) });
        }
        var shared = GroupCrypto.Shared(secret, theirs);
        var isk = GroupCrypto.SessionKey(shared, session.Sid, session.ClientKey, session.ServerKey, client ? mine : theirs, client ? theirs : mine);

        string groupName;
        if (client)
        {
            await channel.SendAsync(new JsonObject { ["t"] = "group-ok", ["mac"] = Convert.ToBase64String(GroupCrypto.Confirmation(isk, true)) });
            JsonObject reply;
            try
            {
                reply = await channel.ExpectAsync("group-ok");
            }
            catch (FerryException e) when (e.Code == "pin" || e.Error == FerryError.ConnectionClosed)
            {
                // Odmowa albo zamknięcie zaraz po naszym potwierdzeniu — tak robiłby ktoś, kto tylko zgaduje PIN.
                GroupFailure(groupId);
                throw new FerryException(FerryError.Remote, "pin");
            }
            if (TryBase64(Str(reply, "mac")) is not { } mac || !GroupCrypto.Confirms(mac, isk, false))
            {
                GroupFailure(groupId);
                throw new FerryException(FerryError.Remote, "pin");
            }
            groupName = FerryGroup.CleanName(Str(reply, "name") ?? "");
        }
        else
        {
            Incoming message;
            try { message = await channel.ReceiveAsync(); }
            catch (FerryException) { GroupFailure(groupId); throw; }
            if (message.Type != "group-ok" || TryBase64(Str(message.Message!, "mac")) is not { } mac || !GroupCrypto.Confirms(mac, isk, true))
            {
                try { await channel.SendAsync(Error("pin")); } catch (FerryException) { }
                GroupFailure(groupId);
                throw new FerryException(FerryError.Remote, "pin");
            }
            groupName = stored?.Name ?? "";
            await channel.SendAsync(new JsonObject
            {
                ["t"] = "group-ok", ["mac"] = Convert.ToBase64String(GroupCrypto.Confirmation(isk, false)), ["name"] = groupName,
            });
        }

        // Udane: zapis jak po parowaniu (nowy klucz po obu stronach), z grupą.
        var key = GroupCrypto.PairKey(isk, session.Sid);
        var existing = Store.Get(session.Peer.Id);
        var groups = (existing?.GroupIds ?? []).Union([groupId]).Order(StringComparer.Ordinal).ToList();
        var peer = (existing ?? new PairedPeer(session.Peer.Id, session.Peer.Name, session.Peer.Platform, key) { ViaGroup = true }) with
        {
            Key = key,
            Name = session.Peer.Name,
            LastHost = remoteHost ?? existing?.LastHost,
            LastPort = remotePort ?? existing?.LastPort,
            Groups = groups,
        };
        Store.Save(peer);
        if (remoteHost != null)
            Addresses.Note(peer.Id, remoteHost, remotePort ?? peer.LastPort ?? DefaultPort, client ? PeerAddresses.Source.Success : PeerAddresses.Source.Incoming);
        Log?.Invoke($"grupa: dołączenie udane ({(client ? "wychodzące" : "przychodzące")})");
        host.Paired(peer);
        host.JoinedGroup(groupId, peer, !client);
        if (client) { try { await channel.SendAsync(new JsonObject { ["t"] = "bye" }); } catch (FerryException) { } }
        return new GroupJoin(peer, groupName);
    }

    private static async Task<byte[]> ReceiveYAsync(SecureChannel channel)
    {
        var json = await channel.ExpectAsync("group-y");
        return TryBase64(Str(json, "y")) is { Length: 32 } y ? y : throw new FerryException(FerryError.Protocol, "zły group-y");
    }

    private static byte[]? TryBase64(string? text)
    {
        if (text == null) return null;
        try { return Convert.FromBase64String(text); } catch (FormatException) { return null; }
    }

    private void GroupFailure(string groupId)
    {
        var locked = Groups?.NoteFailure(groupId) ?? false;
        Log?.Invoke($"grupa: błędny PIN{(locked ? " — grupa zablokowana" : "")}");
        host.GroupPinFailed(groupId, locked);
    }

    /// <summary>Daje znać członkowi grupy, że z niej wychodzimy (group-leave, PROTOCOL 9.5).</summary>
    public async Task NotifyGroupLeaveAsync(string groupId, PairedPeer peer, string remoteHost, int port)
    {
        var session = await OpenSessionAsync(peer, remoteHost, port);
        using var channel = session.Channel;
        if (!session.Has(Caps.Group)) return;
        channel.Frames.SetTimeout(TimeSpan.FromSeconds(10));
        await channel.SendAsync(new JsonObject { ["t"] = "group-leave", ["group"] = groupId });
        await channel.ExpectAsync("ok");
        try { await channel.SendAsync(new JsonObject { ["t"] = "bye" }); } catch (FerryException) { }
    }

    /// <summary>Daje znać członkowi grupy, że nadajemy (albo przestaliśmy) ekran grupie (group-stream, PROTOCOL 9.8).</summary>
    public async Task NotifyGroupStreamAsync(string groupId, bool on, PairedPeer peer, string remoteHost, int port)
    {
        var session = await OpenSessionAsync(peer, remoteHost, port);
        using var channel = session.Channel;
        if (!session.Has(Caps.GroupScreen)) return;
        channel.Frames.SetTimeout(TimeSpan.FromSeconds(10));
        await channel.SendAsync(new JsonObject { ["t"] = "group-stream", ["group"] = groupId, ["on"] = on });
        await channel.ExpectAsync("ok");
        try { await channel.SendAsync(new JsonObject { ["t"] = "bye" }); } catch (FerryException) { }
    }

    /// <summary>group-leave i group-stream od sparowanego komputera. true = to była jedna z nich.</summary>
    private async Task<bool> ServeGroupAsync(string type, JsonObject message, Session session, PairedPeer peer)
    {
        if (type is not ("group-leave" or "group-stream")) return false;
        if (Str(message, "group") is not { Length: > 0 and <= 64 } raw) throw new FerryException(FerryError.Protocol, type);
        var groupId = raw.ToLowerInvariant();
        if (type == "group-leave")
        {
            host.PeerLeftGroup(peer.Id, groupId);
        }
        else
        {
            var on = message["on"] is JsonValue v && v.TryGetValue<bool>(out var b) && b;
            host.GroupStream(peer.Id, groupId, on);
        }
        await session.Channel.SendAsync(Ok());
        return true;
    }
}
