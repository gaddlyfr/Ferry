using System.Text;
using System.Text.Json.Nodes;

namespace Ferry.Core;

/// <summary>To urządzenie w protokole.</summary>
public sealed record LocalIdentity(string Id, string Name, string Platform = "windows")
{
    /// <summary>Obsługiwane rozszerzenia (PROTOCOL 6). Puste = zachowanie wersji 1.0.</summary>
    public IReadOnlySet<string> Caps { get; init; } = Ferry.Core.Caps.All;
}

/// <summary>Rozszerzenia protokołu 1.1.</summary>
public static class Caps
{
    public const string Resume = "resume", ClipImage = "clip-image", Sync = "sync", Screen = "screen", ScreenConfig = "screen-config", Kvm = "kvm", Status = "status", ClipGet = "clip-get", Displays = "displays", KvmDrag = "kvm-drag";
    /// <summary>PROTOCOL 8.4: odbiorca podtrzymuje czekanie na decyzję użytkownika wiadomościami „wait”.</summary>
    public const string Wait = "wait";
    /// <summary>PROTOCOL 8.5: powiadomienie „rozłączyłem Cię / połączyłem z powrotem” (pause/resume).</summary>
    public const string Pause = "pause";
    /// <summary>Wideo H.264 — zgłaszane tylko, gdy strona umie kodować i dekodować (Windows: sonda Media Foundation).</summary>
    public const string H264 = "h264";
    /// <summary>PROTOCOL 9: grupy — dołączanie PIN-em, grupy w rozgłoszeniu, group-leave.</summary>
    public const string Group = "group";
    /// <summary>PROTOCOL 9.7: wspólny folder grupy (pole „group” w sync-*). Osobna funkcja — 1.8.0 pominąłby pole.</summary>
    public const string GroupSync = "group-sync";
    /// <summary>PROTOCOL 9.8: nadawanie ekranu grupie (group-stream).</summary>
    public const string GroupScreen = "group-screen";
    /// <summary>PROTOCOL 7.6, 7.7 (Mac 2.3, Windows 2.3.3): tekst sformatowany w schowku, pliki skopiowane do schowka.</summary>
    public const string ClipRich = "clip-rich", ClipFiles = "clip-files";
    /// <summary>PROTOCOL 7.8: małe pliki bez czekania na „offset” i „ok” po każdym.</summary>
    public const string Pipeline = "pipeline";
    public static readonly IReadOnlySet<string> All = new HashSet<string>
        { Resume, ClipImage, Sync, Screen, ScreenConfig, Kvm, Status, ClipGet, Displays, KvmDrag, Wait, Pause, Group, GroupSync, GroupScreen,
          ClipRich, ClipFiles, Pipeline };
    public static readonly IReadOnlySet<string> None = new HashSet<string>();
}

/// <summary>Wiadomość „hello” (PROTOCOL 3.1).</summary>
public sealed record Hello(string Id, string Name, string Platform, PairMode Mode, byte[] Key, byte[] Nonce)
{
    public IReadOnlySet<string> Caps { get; init; } = Ferry.Core.Caps.None;
    /// <summary>Wersja aplikacji (do diagnozy; opcjonalna).</summary>
    public string? App { get; init; }
    /// <summary>Tylko mode „group” od klienta: id grupy, do której dołącza (PROTOCOL 9).</summary>
    public string? Group { get; init; }

    public static readonly string? AppVersion = System.Reflection.Assembly.GetEntryAssembly()?.GetName().Version is { } v ? v.ToString(3) : null;

    public JsonObject ToJson()
    {
        var json = new JsonObject
        {
            ["t"] = "hello", ["v"] = 1, ["id"] = Id, ["name"] = Name, ["platform"] = Platform,
            ["mode"] = Mode switch { PairMode.Pair => "pair", PairMode.Guest => "guest", PairMode.Group => "group", _ => "paired" },
            ["key"] = Convert.ToBase64String(Key), ["nonce"] = Convert.ToBase64String(Nonce),
        };
        if (Caps.Count > 0) json["caps"] = new JsonArray(Caps.Order().Select(c => (JsonNode)c).ToArray());
        if (App != null) json["app"] = App;
        if (Group != null) json["group"] = Group;
        return json;
    }

    public static Hello Parse(JsonObject json)
    {
        string? Str(string key) => json[key] is JsonValue v && v.TryGetValue<string>(out var s) ? s : null;
        if (Str("t") == "error") throw new FerryException(FerryError.Remote, Str("code") ?? "?", Str("message"));
        if (Str("t") != "hello") throw new FerryException(FerryError.Protocol, "oczekiwano hello");
        if (!(json["v"] is JsonValue ver && ver.TryGetValue<int>(out var v) && v == 1)) throw new FerryException(FerryError.Remote, "version");
        var id = Str("id");
        var mode = Str("mode") switch { "pair" => PairMode.Pair, "paired" => PairMode.Paired, "guest" => PairMode.Guest, "group" => PairMode.Group, _ => (PairMode?)null };
        byte[]? key = TryBase64(Str("key")), nonce = TryBase64(Str("nonce"));
        if (string.IsNullOrEmpty(id) || id.Length > 64 || mode == null || key?.Length != 65 || nonce?.Length != 32)
            throw new FerryException(FerryError.Protocol, "zły hello");
        var name = Str("name") ?? "?";
        var caps = new HashSet<string>();
        if (json["caps"] is JsonArray array)
            foreach (var item in array)
                if (item is JsonValue v2 && v2.TryGetValue<string>(out var c)) caps.Add(c);
        return new Hello(id.ToLowerInvariant(), name.Length > 64 ? name[..64] : name,
            Str("platform") == "windows" ? "windows" : "mac", mode.Value, key, nonce)
        {
            Caps = caps, App = Str("app") is { } a ? a[..Math.Min(a.Length, 32)] : null,
            Group = Str("group") is { Length: > 0 and <= 64 } g ? g.ToLowerInvariant() : null,
        };
    }

    private static byte[]? TryBase64(string? text)
    {
        if (text == null) return null;
        try { return Convert.FromBase64String(text); } catch (FormatException) { return null; }
    }
}

/// <summary>Wynik uzgodnienia: kanał szyfrowany i druga strona.</summary>
public sealed record Session(SecureChannel Channel, Hello Peer, PairMode Mode, string? Code, byte[]? PairKey)
{
    /// <summary>Rozszerzenia dostępne w tej sesji (obie strony je mają).</summary>
    public IReadOnlySet<string> Caps { get; init; } = Ferry.Core.Caps.None;
    public bool Has(string cap) => Caps.Contains(cap);
    /// <summary>Do uzgodnienia z PIN-em (PROTOCOL 9): nonce klienta || nonce serwera i klucze z obu „hello”.</summary>
    public byte[] Sid { get; init; } = [];
    public byte[] ClientKey { get; init; } = [];
    public byte[] ServerKey { get; init; } = [];
}

public static class Handshake
{
    public static byte[] Plain(JsonObject json) => Encoding.UTF8.GetBytes(json.ToJsonString());

    /// <summary>Strona łącząca się. <paramref name="pairedKey"/> = null → parowanie.</summary>
    public static Task<Session> ClientAsync(FrameChannel channel, LocalIdentity identity, byte[]? pairedKey) =>
        ClientAsync(channel, identity, pairedKey == null ? PairMode.Pair : PairMode.Paired, _ => pairedKey);

    /// <summary>Połączenie sparowane z urządzeniem, którego jeszcze nie znamy (np. adres wpisany ręcznie):
    /// klucz wybierany po id z odpowiedzi serwera. Brak klucza → <see cref="FerryError.UnknownDevice"/>.</summary>
    public static Task<Session> ClientAnyAsync(FrameChannel channel, LocalIdentity identity, Func<string, byte[]?> keyFor) =>
        ClientAsync(channel, identity, PairMode.Paired, keyFor);

    /// <summary>Gość (bez parowania) — odbiorca musi mieć włączony tryb gościa.</summary>
    public static Task<Session> ClientGuestAsync(FrameChannel channel, LocalIdentity identity) =>
        ClientAsync(channel, identity, PairMode.Guest, _ => null);

    /// <summary>Dołączenie do grupy (PROTOCOL 9.2): po „hello” trzeba jeszcze uzgodnić PIN (FerryNode.RunGroupJoinAsync).</summary>
    public static Task<Session> ClientGroupAsync(FrameChannel channel, LocalIdentity identity, string group) =>
        ClientAsync(channel, identity, PairMode.Group, _ => null, group);

    private static async Task<Session> ClientAsync(FrameChannel channel, LocalIdentity identity, PairMode mode, Func<string, byte[]?> keyFor,
        string? group = null)
    {
        using var key = FerryCrypto.NewKey();
        var hello = new Hello(identity.Id, identity.Name, identity.Platform, mode, FerryCrypto.PublicKey(key), FerryCrypto.Random(32))
            { Caps = identity.Caps, App = Hello.AppVersion, Group = group };
        await channel.SendAsync(Plain(hello.ToJson()));
        var reply = Hello.Parse(SecureChannel.ParseJson(await channel.ReceiveAsync()));
        var pairedKey = mode != PairMode.Paired ? null : keyFor(reply.Id) ?? throw new FerryException(FerryError.UnknownDevice);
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
        return new Session(secure, reply, mode, keys.Code, keys.PairKey)
        {
            Caps = identity.Caps.Intersect(reply.Caps).ToHashSet(), Sid = [.. hello.Nonce, .. reply.Nonce], ClientKey = hello.Key, ServerKey = reply.Key,
        };
    }

    /// <summary>Strona nasłuchująca. <paramref name="canJoinGroup"/> — null albo kod błędu (no-group, group-locked, busy; PROTOCOL 9.2).</summary>
    public static async Task<Session> ServerAsync(FrameChannel channel, LocalIdentity identity, Func<string, byte[]?> keyFor, Func<bool> canPair,
        Func<bool>? canGuest = null, Func<string, string?>? canJoinGroup = null)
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
        else if (request.Mode == PairMode.Guest)
        {
            if (canGuest?.Invoke() != true)
            {
                await TrySend(channel, new JsonObject { ["t"] = "error", ["code"] = "guest-off" });
                throw new FerryException(FerryError.Remote, "guest-off");
            }
        }
        else if (request.Mode == PairMode.Group)
        {
            var refusal = canJoinGroup == null ? "no-group" : canJoinGroup(request.Group ?? "");
            if (refusal != null)
            {
                await TrySend(channel, new JsonObject { ["t"] = "error", ["code"] = refusal });
                throw new FerryException(FerryError.Remote, refusal);
            }
        }
        else if (!canPair())
        {
            await TrySend(channel, new JsonObject { ["t"] = "error", ["code"] = "busy" });
            throw new FerryException(FerryError.Remote, "busy");
        }
        using var key = FerryCrypto.NewKey();
        var reply = new Hello(identity.Id, identity.Name, identity.Platform, request.Mode, FerryCrypto.PublicKey(key), FerryCrypto.Random(32)) { Caps = identity.Caps, App = Hello.AppVersion };
        var ecdh = FerryCrypto.SharedSecret(key, request.Key);
        await channel.SendAsync(Plain(reply.ToJson()));
        var keys = FerryCrypto.DeriveKeys(request.Mode, ecdh, request.Nonce, reply.Nonce, pairedKey);
        var secure = new SecureChannel(channel, keys.ServerToClient, keys.ClientToServer);
        if (request.Mode == PairMode.Paired)
        {
            await secure.ExpectAsync("auth");
            await secure.SendAsync(new JsonObject { ["t"] = "auth" });
        }
        return new Session(secure, request, request.Mode, keys.Code, keys.PairKey)
        {
            Caps = identity.Caps.Intersect(request.Caps).ToHashSet(), Sid = [.. request.Nonce, .. reply.Nonce], ClientKey = request.Key, ServerKey = reply.Key,
        };
    }

    private static async Task TrySend(FrameChannel channel, JsonObject json)
    {
        try { await channel.SendAsync(Plain(json)); } catch (FerryException) { /* i tak zamykamy */ }
    }
}
