using System.Text.Json;

namespace Ferry.Core;

/// <summary>Kolory okna „Sieć” — te same co na Macu (GraphPalette w NetworkView.swift).</summary>
public static class GraphPalette
{
    /// <summary>Ten komputer — „słońce” w środku.</summary>
    public const int Me = 0xFFE7A8;
    /// <summary>Klucz własnego koloru tego komputera w zapisanych kolorach.</summary>
    public const string MeKey = "me";
    public const int Other = 0x8E8E93;
    public const int Folder = 0x5BC0EB;
    public const int Group = 0xC4B5FD;
    public const int Packet = 0xFFF1C4;
    public const int OfflineGray = 0x5C5F70;
    public const int Background = 0x01010F;
    public static readonly int[] Devices = [0x3A8DFF, 0xB061FF, 0xFF8A2A, 0x4FE08A, 0xFF5FA2, 0x3FE0E0, 0xFFC94A, 0xA3E635];

    public static int Device(int slot) => Devices[slot % Devices.Length];

    /// <summary>Kolor komputera: wybrany przez użytkownika albo z palety wg stałego numeru.</summary>
    public static int? DeviceHex(string? deviceId, NetworkGraph graph)
    {
        if (deviceId == null) return null;
        if (graph.CustomColors.TryGetValue(deviceId, out var custom)) return custom;
        return graph.ColorSlot(deviceId) is { } slot ? Device(slot) : null;
    }

    public static Dictionary<string, int> Decode(string? json)
    {
        try { return json == null ? new() : JsonSerializer.Deserialize<Dictionary<string, int>>(json) ?? new(); }
        catch (JsonException) { return new(); }
    }

    public static string Encode(IReadOnlyDictionary<string, int> colors) => JsonSerializer.Serialize(colors);

    public static int Hex(GraphNode node, NetworkGraph graph)
    {
        var color = LiveHex(node, graph);
        // Poza siecią: szary z odrobiną koloru komputera (widać, czyje to pliki).
        return graph.IsOffline(node.DeviceId) ? Mix(color, OfflineGray, 0.78) : color;
    }

    private static int LiveHex(GraphNode node, NetworkGraph graph)
    {
        var @base = DeviceHex(node.DeviceId, graph) ?? Other;
        // Przesyłki w grupie: kolor grupy (wysłane jaśniejsze).
        if (node.GroupId != null && node.IsFile) return node.Kind == GraphKind.Sent ? Lighter(Group, 0.35) : Group;
        return node.Kind switch
        {
            GraphKind.Me => graph.CustomColors.TryGetValue(MeKey, out var me) ? me : Me,
            GraphKind.Folder => Folder,
            GraphKind.Group => Group,
            GraphKind.Device or GraphKind.Received => @base,
            GraphKind.Sent => Lighter(@base, 0.4),
            _ => Lighter(@base, 0.18),
        };
    }

    public static int Mix(int a, int b, double amount)
    {
        int Channel(int shift)
        {
            double x = (a >> shift) & 0xFF, y = (b >> shift) & 0xFF;
            return (int)Math.Round(x + (y - x) * amount, MidpointRounding.AwayFromZero) << shift;
        }
        return Channel(16) | Channel(8) | Channel(0);
    }

    public static int Lighter(int hex, double amount)
    {
        int Channel(int shift)
        {
            double value = (hex >> shift) & 0xFF;
            return (int)Math.Round(value + (255 - value) * amount, MidpointRounding.AwayFromZero) << shift;
        }
        return Channel(16) | Channel(8) | Channel(0);
    }
}
