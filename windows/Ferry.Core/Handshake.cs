using System.Text;
using System.Text.Json.Nodes;

namespace Ferry.Core;

/// <summary>To urządzenie w protokole.</summary>
public sealed record LocalIdentity(string Id, string Name, string Platform = "windows");

/// <summary>Wiadomość „hello” (PROTOCOL 3.1).</summary>
public sealed record Hello(string Id, string Name, string Platform, PairMode Mode, byte[] Key, byte[] Nonce)
{
    public JsonObject ToJson() => new()
    {
        ["t"] = "hello", ["v"] = 1, ["id"] = Id, ["name"] = Name, ["platform"] = Platform,
        ["mode"] = Mode == PairMode.Pair ? "pair" : "paired",
        ["key"] = Convert.ToBase64String(Key), ["nonce"] = Convert.ToBase64String(Nonce),
    };

    public static Hello Parse(JsonObject json)
    {
        string? Str(string key) => json[key] is JsonValue v && v.TryGetValue<string>(out var s) ? s : null;
        if (Str("t") == "error") throw new FerryException(FerryError.Remote, Str("code") ?? "?", Str("message"));
        if (Str("t") != "hello") throw new FerryException(FerryError.Protocol, "oczekiwano hello");
        if (!(json["v"] is JsonValue ver && ver.TryGetValue<int>(out var v) && v == 1)) throw new FerryException(FerryError.Remote, "version");
        var id = Str("id");
        var mode = Str("mode") switch { "pair" => PairMode.Pair, "paired" => PairMode.Paired, _ => (PairMode?)null };
        byte[]? key = TryBase64(Str("key")), nonce = TryBase64(Str("nonce"));
        if (string.IsNullOrEmpty(id) || id.Length > 64 || mode == null || key?.Length != 65 || nonce?.Length != 32)
            throw new FerryException(FerryError.Protocol, "zły hello");
        var name = Str("name") ?? "?";
        return new Hello(id.ToLowerInvariant(), name.Length > 64 ? name[..64] : name,
            Str("platform") == "mac" ? "mac" : Str("platform") == "windows" ? "windows" : "mac", mode.Value, key, nonce);
    }

    private static byte[]? TryBase64(string? text)
    {
        if (text == null) return null;
        try { return Convert.FromBase64String(text); } catch (FormatException) { return null; }
    }
}

/// <summary>Wynik uzgodnienia: kanał szyfrowany i druga strona.</summary>
public sealed record Session(SecureChannel Channel, Hello Peer, PairMode Mode, string? Code, byte[]? PairKey);

public static class Handshake
{
    public static byte[] Plain(JsonObject json) => Encoding.UTF8.GetBytes(json.ToJsonString());

    /// <summary>Strona łącząca się. <paramref name="pairedKey"/> = null → parowanie.</summary>
    public static async Task<Session> ClientAsync(FrameChannel channel, LocalIdentity identity, byte[]? pairedKey)
    {
        var mode = pairedKey == null ? PairMode.Pair : PairMode.Paired;
        using var key = FerryCrypto.NewKey();
        var hello = new Hello(identity.Id, identity.Name, identity.Platform, mode, FerryCrypto.PublicKey(key), FerryCrypto.Random(32));
        await channel.SendAsync(Plain(hello.ToJson()));
        var reply = Hello.Parse(SecureChannel.ParseJson(await channel.ReceiveAsync()));
        var ecdh = FerryCrypto.SharedSecret(key, reply.Key);
        var keys = FerryCrypto.DeriveKeys(mode, ecdh, hello.Nonce, reply.Nonce, pairedKey);
        var secure = new SecureChannel(channel, keys.ClientToServer, keys.ServerToClient);
        if (mode == PairMode.Paired)
        {
            await secure.SendAsync(new JsonObject { ["t"] = "auth" });
            try
            {
                await secure.ExpectAsync("auth");
            }
            catch (FerryException e) when (e.Error is FerryError.ConnectionClosed or FerryError.Protocol)
            {
                // Serwer nie odszyfrował naszego „auth” — klucze się nie zgadzają.
                throw new FerryException(FerryError.UnknownDevice);
            }
        }
        return new Session(secure, reply, mode, keys.Code, keys.PairKey);
    }

    /// <summary>Strona nasłuchująca.</summary>
    public static async Task<Session> ServerAsync(FrameChannel channel, LocalIdentity identity, Func<string, byte[]?> keyFor, Func<bool> canPair)
    {
        Hello request;
        try
        {
            request = Hello.Parse(SecureChannel.ParseJson(await channel.ReceiveAsync()));
        }
        catch (FerryException e) when (e.Code == "version")
        {
            await TrySend(channel, new JsonObject { ["t"] = "error", ["code"] = "version" });
            throw;
        }
        byte[]? pairedKey = null;
        if (request.Mode == PairMode.Paired)
        {
            pairedKey = keyFor(request.Id);
            if (pairedKey == null)
            {
                await TrySend(channel, new JsonObject { ["t"] = "error", ["code"] = "unknown-device" });
                throw new FerryException(FerryError.UnknownDevice);
            }
        }
        else if (!canPair())
        {
            await TrySend(channel, new JsonObject { ["t"] = "error", ["code"] = "busy" });
            throw new FerryException(FerryError.Remote, "busy");
        }
        using var key = FerryCrypto.NewKey();
        var reply = new Hello(identity.Id, identity.Name, identity.Platform, request.Mode, FerryCrypto.PublicKey(key), FerryCrypto.Random(32));
        var ecdh = FerryCrypto.SharedSecret(key, request.Key);
        await channel.SendAsync(Plain(reply.ToJson()));
        var keys = FerryCrypto.DeriveKeys(request.Mode, ecdh, request.Nonce, reply.Nonce, pairedKey);
        var secure = new SecureChannel(channel, keys.ServerToClient, keys.ClientToServer);
        if (request.Mode == PairMode.Paired)
        {
            await secure.ExpectAsync("auth");
            await secure.SendAsync(new JsonObject { ["t"] = "auth" });
        }
        return new Session(secure, request, request.Mode, keys.Code, keys.PairKey);
    }

    private static async Task TrySend(FrameChannel channel, JsonObject json)
    {
        try { await channel.SendAsync(Plain(json)); } catch (FerryException) { /* i tak zamykamy */ }
    }
}
