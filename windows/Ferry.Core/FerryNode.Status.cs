using System.Text.Json.Nodes;

namespace Ferry.Core;

/// <summary>Stan komputera (PROTOCOL 6.6): bateria, procesor, pamięć, dysk, czas pracy.</summary>
public sealed record PeerStatus(double? Battery, bool Charging, double Cpu, double Ram, long DiskFree, long DiskTotal, double Uptime)
{
    public JsonObject ToJson()
    {
        var json = new JsonObject
        {
            ["t"] = "status", ["charging"] = Charging, ["cpu"] = Math.Round(Cpu, 3), ["ram"] = Math.Round(Ram, 3),
            ["diskFree"] = DiskFree, ["diskTotal"] = DiskTotal, ["uptime"] = Math.Round(Uptime),
        };
        if (Battery is { } b) json["battery"] = Math.Round(b, 3);
        return json;
    }

    public static PeerStatus Parse(JsonObject json) => new(
        FerryNode.Double(json, "battery") is { } b ? Math.Clamp(b, 0, 1) : null,
        json["charging"] is JsonValue c && c.TryGetValue<bool>(out var charging) && charging,
        Math.Clamp(FerryNode.Double(json, "cpu") ?? 0, 0, 1),
        Math.Clamp(FerryNode.Double(json, "ram") ?? 0, 0, 1),
        Math.Max(0, FerryNode.Long(json, "diskFree")),
        Math.Max(0, FerryNode.Long(json, "diskTotal")),
        Math.Max(0, FerryNode.Double(json, "uptime") ?? 0));
}

public sealed partial class FerryNode
{
    /// <summary>Źródło stanu tego komputera; null = nie udostępniamy (odpowiedź „disabled”).</summary>
    public Func<PeerStatus?>? StatusProvider { get; set; }

    private async Task<bool> ServeStatusAsync(string type, Session session)
    {
        if (type != "status") return false;
        var status = StatusProvider?.Invoke();
        await session.Channel.SendAsync(status?.ToJson() ?? Error("disabled"));
        return true;
    }

    /// <summary>Pyta drugi komputer o stan. Starsza wersja bez „status” → błąd „unsupported”.</summary>
    public async Task<PeerStatus> GetStatusAsync(PairedPeer peer, string remoteHost, int port)
    {
        var session = await OpenSessionAsync(peer, remoteHost, port);
        using var channel = session.Channel;
        if (!session.Has(Caps.Status)) throw new FerryException(FerryError.Remote, "unsupported");
        channel.Frames.SetTimeout(TimeSpan.FromSeconds(10));
        await channel.SendAsync(new JsonObject { ["t"] = "status" });
        var reply = await channel.ExpectAsync("status");
        try { await channel.SendAsync(new JsonObject { ["t"] = "bye" }); } catch (FerryException) { }
        return PeerStatus.Parse(reply);
    }
}
