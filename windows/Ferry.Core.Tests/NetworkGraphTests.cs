using System.Numerics;
using Ferry.Core;
using Xunit;

namespace Ferry.Core.Tests;

/// <summary>Okno „Sieć”: budowa grafu i układ na siłach (jak NetworkGraphTests.swift).</summary>
public class NetworkGraphTests
{
    private const string Root = @"C:\Ferry Sync";

    private static List<GraphDevice> Devices() =>
    [
        new("pc", "PC", "windows", true, true),
        new("air", "Air", "mac", true, false),
        new("obcy", "Obcy", "windows", false, false),
    ];

    private static GraphHistory Entry(string peer, bool incoming, string[] paths, bool ok = true, double minutes = 0, string? group = null) =>
        new(DateTime.UnixEpoch.AddSeconds(1_000_000 + minutes * 60), peer, peer, incoming, ok, paths, group);

    private static NetworkGraph.SyncFolderInfo Folder(string device, IReadOnlyList<NetworkGraph.SyncFile> files) => new(device, "PC", Root, files);

    [Fact]
    public void BuildsDevicesSyncFolderAndHistory()
    {
        var files = new List<NetworkGraph.SyncFile> { new("a.txt", 10), new("Zdjęcia/1.jpg", 2000), new("Zdjęcia/2.jpg", 3000) };
        var history = new[]
        {
            Entry("pc", true, ["/d/raport.pdf", "/d/raport.pdf"]), Entry("pc", false, [@"C:\x\wyslany.zip"]),
            Entry("pc", true, ["/d/zly.bin"], ok: false), Entry("nieznany", true, ["/d/z.txt"]),
        };
        var graph = NetworkGraph.Build("PC", Devices(), [Folder("pc", files)], history);
        Assert.Equal(GraphKind.Me, graph.Nodes[0].Kind);
        // Niesparowany poza siecią nie jest pokazywany.
        Assert.Equal(["Air", "PC", "nieznany"], graph.Nodes.Where(n => n.Kind == GraphKind.Device).Select(n => n.Label));
        Assert.Equal(3, graph.DeviceCount);
        Assert.NotNull(graph.IndexOf("sync:pc"));
        // Jedna kulka na element: plik „a.txt” i podfolder „Zdjęcia” (2 pliki, 5000 B).
        Assert.Equal(["a.txt"], graph.Nodes.Where(n => n.Kind == GraphKind.SyncFile).Select(n => n.Label));
        Assert.Null(graph.IndexOf("syncf:pc:Zdjęcia/1.jpg"));
        var photos = graph.Nodes[graph.IndexOf("sync:pc/Zdjęcia")!.Value];
        Assert.Equal(2, photos.ItemCount);
        Assert.Equal(5000, photos.Size);
        int sync = graph.IndexOf("sync:pc")!.Value, pc = graph.IndexOf("dev:pc")!.Value;
        Assert.Contains(graph.Links, l => (l.A == pc && l.B == sync) || (l.A == sync && l.B == pc));
        // Historia: tylko udane, bez powtórek; komputer spoza listy pojawia się z historii, na szaro.
        Assert.NotNull(graph.IndexOf("dev:nieznany"));
        Assert.True(graph.IsOffline("nieznany"));
        Assert.Equal(["raport.pdf", "z.txt"], graph.Nodes.Where(n => n.Kind == GraphKind.Received).Select(n => n.Label));
        Assert.Equal(["wyslany.zip"], graph.Nodes.Where(n => n.Kind == GraphKind.Sent).Select(n => n.Label));
        Assert.Equal(4, graph.FileCount);
        // Każdy komputer ma swój kolor, pliki — kolor swojego komputera (wysłane jaśniejsze).
        Assert.Equal(["air", "pc", "nieznany"], graph.DeviceIds);
        var pcColor = GraphPalette.Hex(graph.Nodes[pc], graph);
        Assert.NotEqual(pcColor, GraphPalette.Hex(graph.Nodes[graph.IndexOf("dev:air")!.Value], graph));
        Assert.Equal(pcColor, GraphPalette.Hex(graph.Nodes.First(n => n.Kind == GraphKind.Received), graph));
        Assert.Equal(GraphPalette.Lighter(pcColor, 0.4), GraphPalette.Hex(graph.Nodes.First(n => n.Kind == GraphKind.Sent), graph));
        Assert.Equal(0x808080, GraphPalette.Lighter(0x000000, 0.5));
        // Własny kolor komputera zmienia też kolor jego plików.
        var custom = NetworkGraph.Build("PC", Devices(), [Folder("pc", files)], history, customColors: new Dictionary<string, int> { ["pc"] = 0x112233 });
        Assert.Equal(0x112233, GraphPalette.Hex(custom.Nodes[custom.IndexOf("dev:pc")!.Value], custom));
        Assert.Equal(0x112233, GraphPalette.Hex(custom.Nodes.First(n => n.Kind == GraphKind.Received), custom));
        Assert.Equal(new Dictionary<string, int> { ["pc"] = 0x112233 }, GraphPalette.Decode(GraphPalette.Encode(new Dictionary<string, int> { ["pc"] = 0x112233 })));
        Assert.Empty(GraphPalette.Decode("zepsute"));
        // Kolor komputera na stałe: nowy komputer (alfabetycznie wcześniej) nie zmienia kolorów pozostałych.
        var slots = graph.ColorSlots.ToDictionary();
        var more = Devices();
        more.Add(new GraphDevice("aaa", "Aaa nowy", "mac", true, true));
        var later = NetworkGraph.Build("PC", more, [], [], colorSlots: slots);
        Assert.Equal(slots["pc"], later.ColorSlot("pc"));
        Assert.Equal(slots["air"], later.ColorSlot("air"));
        Assert.DoesNotContain(later.ColorSlot("aaa")!.Value, slots.Values);
        // Poza siecią: komputer i jego pliki szare.
        var air = graph.Nodes[graph.IndexOf("dev:air")!.Value];
        Assert.True(graph.IsOffline("air"));
        Assert.NotEqual(GraphPalette.DeviceHex("air", graph), GraphPalette.Hex(air, graph));
        Assert.False(graph.IsOffline("pc"));
        var sun = NetworkGraph.Build("PC", Devices(), [], [], customColors: new Dictionary<string, int> { [GraphPalette.MeKey] = 0x445566 });
        Assert.Equal(0x445566, GraphPalette.Hex(sun.Nodes[0], sun));
        Assert.Equal(GraphPalette.Me, GraphPalette.Hex(graph.Nodes[0], graph));
        Assert.Equal(graph.Nodes.Count, graph.Links.Count); // drzewo (n−1) + dodatkowe połączenie folderu z PC
    }

    [Fact]
    public void GroupLinksMeAndMembers()
    {
        var group = new NetworkGraph.GroupInfo("g1", "Biuro", ["pc", "air", "nieznany"]);
        var graph = NetworkGraph.Build("PC", Devices(), [], [], [group]);
        var index = graph.IndexOf("group:g1")!.Value;
        Assert.Equal("Biuro", graph.Nodes[index].Label);
        Assert.Equal(GraphKind.Group, graph.Nodes[index].Kind);
        Assert.Equal(1, graph.GroupCount);
        var linked = graph.Links.Where(l => l.A == index || l.B == index).Select(l => graph.Nodes[l.A == index ? l.B : l.A].Id).ToHashSet();
        Assert.Equal(new HashSet<string> { "me", "dev:pc", "dev:air" }, linked);
        Assert.Null(NetworkGraph.Build("PC", Devices(), [], [], [group], showGroups: false).IndexOf("group:g1"));
    }

    [Fact]
    public void GroupHistoryHangsOnGroup()
    {
        var toPc = Entry("pc", false, ["/x/raport.pdf"], group: "g1");
        var toAir = Entry("air", false, ["/x/raport.pdf"], group: "g1");
        var plain = Entry("pc", true, ["/x/zwykly.txt"]);
        var group = new NetworkGraph.GroupInfo("g1", "Biuro", ["pc", "air"]);
        var graph = NetworkGraph.Build("PC", Devices(), [], [toPc, toAir, plain], [group]);
        var file = graph.IndexOf("gout:g1:/x/raport.pdf")!.Value;
        Assert.Equal(graph.IndexOf("group:g1"), graph.Parent(file));
        Assert.Single(graph.Nodes, n => n.Label == "raport.pdf");
        Assert.NotNull(graph.IndexOf("in:pc:/x/zwykly.txt"));
        var hidden = NetworkGraph.Build("PC", Devices(), [], [toPc, toAir], [group], showGroups: false);
        Assert.NotNull(hidden.IndexOf("out:pc:/x/raport.pdf"));
    }

    [Fact]
    public void GroupSyncFolderHangsOnGroup()
    {
        var group = new NetworkGraph.GroupInfo("g1", "Biuro", ["pc"]);
        var info = new NetworkGraph.SyncFolderInfo("group:g1", "Biuro", Root + @"\Biuro", [new("plan.txt", 10), new("Dokumenty/a.pdf", 5)], "g1");
        var graph = NetworkGraph.Build("PC", Devices(), [info], [], [group]);
        var folder = graph.IndexOf("sync:group-g1")!.Value;
        Assert.Equal(graph.IndexOf("group:g1"), graph.Parent(folder));
        Assert.Equal("g1", graph.Nodes[folder].GroupId);
        Assert.NotNull(graph.IndexOf("syncf:group-g1:plan.txt"));
        Assert.NotNull(graph.IndexOf("sync:group-g1/Dokumenty"));
        Assert.Null(NetworkGraph.Build("PC", Devices(), [info], [], [group], showGroups: false).IndexOf("sync:group-g1"));
    }

    [Fact]
    public void TogglesAndLimits()
    {
        var many = Enumerable.Range(0, 500).Select(i => new NetworkGraph.SyncFile($"f{i}.txt", 1)).ToList();
        var history = Enumerable.Range(0, 60).Select(i => Entry("pc", true, [$"/d/{i}.txt"], minutes: i)).ToList();
        var full = NetworkGraph.Build("PC", Devices(), [Folder("pc", many)], history);
        Assert.Equal(NetworkGraph.SyncFileLimit, full.Nodes.Count(n => n.Kind == GraphKind.SyncFile));
        var received = full.Nodes.Where(n => n.Kind == GraphKind.Received).ToList();
        Assert.Equal(NetworkGraph.HistoryPerDevice, received.Count);
        Assert.Equal("59.txt", received[0].Label); // najnowsze pierwsze
        Assert.Equal(3, NetworkGraph.Build("PC", Devices(), [Folder("pc", many)], history, showSync: false, showHistory: false).Nodes.Count);
        Assert.Null(NetworkGraph.Build("PC", Devices(), [Folder("nie-ma", many)], []).IndexOf("sync:nie-ma"));
    }

    [Fact]
    public void LayoutSettlesAndKeepsPositions()
    {
        var files = Enumerable.Range(0, 40).Select(i => new NetworkGraph.SyncFile($"f{i}.txt", 100)).ToList();
        var graph = NetworkGraph.Build("PC", Devices(), [Folder("pc", files)], []);
        var layout = new ForceLayout();
        layout.Update(graph);
        layout.Settle(2000);
        Assert.False(layout.IsMoving);
        Assert.Equal(Vector3.Zero, layout.Positions[0]);
        Assert.DoesNotContain(layout.Positions, p => !float.IsFinite(p.X) || !float.IsFinite(p.Y) || !float.IsFinite(p.Z));
        Vector3 folder = layout.PositionOf("sync:pc")!.Value, file = layout.PositionOf("syncf:pc:f3.txt")!.Value, pc = layout.PositionOf("dev:pc")!.Value;
        Assert.True(Vector3.Distance(folder, file) < pc.Length());
        var more = NetworkGraph.Build("PC", Devices(), [Folder("pc", [.. files, new("nowy.txt", 1)])], []);
        layout.Update(more);
        Assert.Equal(pc, layout.PositionOf("dev:pc"));
        Assert.NotNull(layout.PositionOf("syncf:pc:nowy.txt"));
    }
}
