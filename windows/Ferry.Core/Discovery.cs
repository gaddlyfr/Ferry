using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;
using System.Text.Json.Nodes;

namespace Ferry.Core;

/// <summary>Grupa ogłaszana w rozgłoszeniu (bez PIN-u) — PROTOCOL 9.1.</summary>
public sealed record AdvertisedGroup(string Id, string Name);

/// <summary>Usłyszane urządzenie.</summary>
public sealed record Beacon(string Id, string Name, string Platform, string Host, int Port, DateTime Seen, bool Guest = false)
{
    public IReadOnlyList<AdvertisedGroup> Groups { get; init; } = [];
    public const int MaxGroups = 8;
    public const int MaxPayload = 1200;

    /// <summary>{"ferry":1,"id":…,"name":…,"platform":…,"port":…} (PROTOCOL 1).</summary>
    public static Beacon? Parse(byte[] data, string host, DateTime? now = null)
    {
        try
        {
            if (JsonNode.Parse(data) is not JsonObject json) return null;
            if (FerryNode.Long(json, "ferry") != 1) return null;
            var id = FerryNode.Str(json, "id");
            var port = FerryNode.Long(json, "port");
            if (string.IsNullOrEmpty(id) || id.Length > 64 || port is < 1 or > 65535) return null;
            var name = FerryNode.Str(json, "name") ?? "?";
            var groups = new List<AdvertisedGroup>();
            if (json["groups"] is JsonArray list)
                foreach (var item in list.Take(MaxGroups))
                    if (item is JsonObject g && FerryNode.Str(g, "id") is { Length: > 0 and <= 64 } gid)
                        groups.Add(new AdvertisedGroup(gid.ToLowerInvariant(), FerryGroup.CleanName(FerryNode.Str(g, "name") ?? "?")));
            return new Beacon(id.ToLowerInvariant(), name.Length > 64 ? name[..64] : name,
                FerryNode.Str(json, "platform") == "windows" ? "windows" : "mac", host, (int)port, now ?? DateTime.UtcNow,
                json["guest"] is JsonValue gv && gv.TryGetValue<bool>(out var guest) && guest) { Groups = groups };
        }
        catch (Exception)
        {
            return null;
        }
    }

    /// <summary>guest = tryb gościa włączony (PROTOCOL 7.4) — pole tylko wtedy, żeby rozgłoszenie było takie jak w 1.0.
    /// groups — tylko, gdy niepuste; całe rozgłoszenie ≤ 1200 bajtów (nadmiarowe grupy pomijane, PROTOCOL 9.1).</summary>
    public static byte[] Payload(LocalIdentity identity, int port, bool guest = false, IReadOnlyList<AdvertisedGroup>? groups = null)
    {
        var json = new JsonObject
        {
            ["ferry"] = 1, ["id"] = identity.Id, ["name"] = identity.Name, ["platform"] = identity.Platform, ["port"] = port,
        };
        if (guest) json["guest"] = true;
        var list = (groups ?? []).Take(MaxGroups).ToList();
        while (list.Count > 0)
        {
            json["groups"] = new JsonArray(list.Select(g => (JsonNode)new JsonObject { ["id"] = g.Id, ["name"] = g.Name }).ToArray());
            var data = Encoding.UTF8.GetBytes(json.ToJsonString());
            if (data.Length <= MaxPayload) return data;
            list.RemoveAt(list.Count - 1);
        }
        json.Remove("groups");
        return Encoding.UTF8.GetBytes(json.ToJsonString());
    }
}

/// <summary>Rozgłoszenia UDP na porcie 47801 (wysyłanie co 5 s + nasłuch).</summary>
public sealed class Discovery(LocalIdentity identity, int tcpPort, Action<Beacon> onBeacon, int udpPort = Discovery.DefaultPort) : IDisposable
{
    public const int DefaultPort = 47801;
    public static readonly TimeSpan Interval = TimeSpan.FromSeconds(5);

    private UdpClient? _udp;
    private Timer? _timer;
    private readonly CancellationTokenSource _stop = new();

    public void Start()
    {
        var udp = new UdpClient();
        udp.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
        udp.EnableBroadcast = true;
        udp.Client.Bind(new IPEndPoint(IPAddress.Any, udpPort));
        _udp = udp;
        _ = ReceiveLoopAsync(udp);
        _timer = new Timer(_ => Announce(), null, TimeSpan.Zero, Interval);
    }

    /// <summary>Tryb gościa włączony — rozgłaszany, żeby niesparowane urządzenia mogły wysłać pliki.</summary>
    public Func<bool>? Guest { get; set; }

    /// <summary>Grupy tego komputera do rozgłoszenia (PROTOCOL 9.1).</summary>
    public Func<IReadOnlyList<AdvertisedGroup>>? Groups { get; set; }

    public void AnnounceNow() => Task.Run(Announce);

    private void Announce()
    {
        var udp = _udp;
        if (udp == null) return;
        var payload = Beacon.Payload(identity, tcpPort, Guest?.Invoke() == true, Groups?.Invoke());
        foreach (var target in BroadcastAddresses().Append(IPAddress.Broadcast).Distinct())
        {
            try { udp.Send(payload, payload.Length, new IPEndPoint(target, udpPort)); }
            catch (Exception) { /* interfejs mógł zniknąć */ }
        }
    }

    private async Task ReceiveLoopAsync(UdpClient udp)
    {
        while (!_stop.IsCancellationRequested)
        {
            UdpReceiveResult result;
            try
            {
                result = await udp.ReceiveAsync(_stop.Token);
            }
            catch (OperationCanceledException) { return; }
            catch (ObjectDisposedException) { return; }
            catch (SocketException) { continue; } // np. ICMP „port niedostępny” na Windows
            var beacon = Beacon.Parse(result.Buffer, result.RemoteEndPoint.Address.MapToIPv4().ToString());
            if (beacon != null && beacon.Id != identity.Id) onBeacon(beacon);
        }
    }

    /// <summary>Adresy rozgłoszeniowe podsieci aktywnych interfejsów IPv4 (np. 192.168.1.255).</summary>
    public static IEnumerable<IPAddress> BroadcastAddresses()
    {
        foreach (var info in UnicastAddresses())
        {
            var address = info.Address.GetAddressBytes();
            var mask = info.IPv4Mask?.GetAddressBytes();
            if (mask == null || mask.Length != 4 || mask.All(b => b == 0)) continue;
            var broadcast = new byte[4];
            for (int i = 0; i < 4; i++) broadcast[i] = (byte)(address[i] | ~mask[i]);
            yield return new IPAddress(broadcast);
        }
    }

    /// <summary>Lokalne adresy IPv4 (do pokazania przy dodawaniu ręcznym na drugim komputerze).</summary>
    public static IEnumerable<string> LocalAddresses() =>
        UnicastAddresses().Select(a => a.Address.ToString()).Where(a => !a.StartsWith("169.254.")).Distinct().Order();

    private static IEnumerable<UnicastIPAddressInformation> UnicastAddresses()
    {
        NetworkInterface[] interfaces;
        try { interfaces = NetworkInterface.GetAllNetworkInterfaces(); } catch (NetworkInformationException) { yield break; }
        foreach (var nic in interfaces)
        {
            if (nic.OperationalStatus != OperationalStatus.Up || nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
            IPInterfaceProperties props;
            try { props = nic.GetIPProperties(); } catch (Exception) { continue; }
            foreach (var unicast in props.UnicastAddresses)
                if (unicast.Address.AddressFamily == AddressFamily.InterNetwork) yield return unicast;
        }
    }

    public void Dispose()
    {
        _stop.Cancel();
        _timer?.Dispose();
        _udp?.Dispose();
        _udp = null;
    }
}
