using Ferry.Core;
using Xunit;

namespace Ferry.Core.Tests;

public sealed class KvmLayoutTests
{
    // Dwa monitory: główny 1920×1080 i po prawej wyższy 1440×2560 (pionowo), wyrównane do góry.
    private static readonly Box Main = new(0, 0, 1920, 1080), Side = new(1920, 0, 1440, 2560);
    private static readonly Box[] Monitors = [Main, Side];

    [Fact]
    public void SnapsToNearestFreeEdgeWithoutOverlap()
    {
        // Upuszczony trochę na prawo od bocznego monitora — przykleja się do jego prawej krawędzi.
        var layout = KvmLayout.Snap(Monitors, new Box(3500, 300, 1920, 1080))!;
        Assert.Equal(Side, layout.Monitor);
        Assert.Equal(ScreenEdge.Right, layout.Edge);
        Assert.Equal(new Box(3360, 300, 1920, 1080), layout.Remote);

        // Pod głównym — dolna krawędź głównego (nie nachodzi na boczny).
        layout = KvmLayout.Snap(Monitors, new Box(0, 1250, 1600, 900))!;
        Assert.Equal(Main, layout.Monitor);
        Assert.Equal(ScreenEdge.Bottom, layout.Edge);
        Assert.Equal(1080, layout.Remote.Y);
        Assert.DoesNotContain(Monitors, m => m.Overlaps(layout.Remote));
    }

    [Fact]
    public void SharedEdgeBetweenMonitorsIsNeverChosen()
    {
        // Środek między monitorami: prawa krawędź głównego jest zajęta przez boczny.
        var layout = KvmLayout.Snap(Monitors, new Box(1500, 200, 800, 600))!;
        Assert.False(layout is { Monitor: var m, Edge: ScreenEdge.Right } && m == Main);
        Assert.DoesNotContain(Monitors, m => m.Overlaps(layout.Remote));
    }

    [Fact]
    public void ExitOnlyThroughSharedSegmentAndEntryMapsBack()
    {
        var layout = new KvmLayout(Side, ScreenEdge.Right, new Box(3360, 1000, 1920, 1080));
        Assert.Null(layout.Exit(3359, 500));            // przy krawędzi, ale nad drugim komputerem
        Assert.Null(layout.Exit(3000, 1500));           // nie przy krawędzi
        Assert.Equal(0.5, layout.Exit(3359, 1540)!.Value, 3);
        var (x, y) = layout.Entry(0.5, 40);
        Assert.Equal((3359 - 40, 1540), (x, y));
        // Pozycja spoza wspólnego odcinka trafia na jego koniec.
        Assert.Equal(1000, layout.Entry(-1, 0).Y);
    }

    [Fact]
    public void WholeDesktopMatchesOldBehavior()
    {
        var desktop = new Box(0, 0, 3360, 2560);
        var layout = KvmLayout.Whole(desktop, ScreenEdge.Left);
        Assert.Equal(0.25, layout.Exit(0, 640)!.Value, 3);
        Assert.Equal((40, 1280), layout.Entry(0.5, 40));
    }

    // ---- Kilka ekranów drugiego komputera (1.8.7) — te same przypadki co w KvmLayoutTests.swift

    private static readonly DisplayInfo[] Pc =
    [
        new(0, "Główny", 1920, 1080, true) { Frame = new Box(0, 0, 1920, 1080) },
        new(1, "Ekran 2", 1920, 1080, false) { Frame = new Box(1920, 0, 1920, 1080) },
    ];

    [Fact]
    public void GroupSnapsWithItsNearestMonitorAndKeepsShape()
    {
        Box[] mac = [new(0, 0, 1440, 900)];
        var group = KvmLayout.Group(Pc, 900, null, 1500, 0)!;
        Assert.Equal([new Box(1500, 0, 1600, 900), new Box(3100, 0, 1600, 900)], group.Select(g => g.Box));
        var snapped = KvmLayout.SnapGroup(mac, group)!.Value;
        Assert.Equal(ScreenEdge.Right, snapped.Layout.Edge);
        Assert.Equal(0, snapped.Layout.Display);
        Assert.Equal(new Box(1440, 0, 1600, 900), snapped.Layout.Remote);
        Assert.Equal(-60, snapped.Dx);
        var left = KvmLayout.SnapGroup(mac, KvmLayout.Group(Pc, 900, 1, -1700, 50)!)!.Value;
        Assert.Equal(ScreenEdge.Left, left.Layout.Edge);
        Assert.Equal(1, left.Layout.Display);
        Assert.Equal(0, left.Layout.Remote.Right);
    }

    [Fact]
    public void GroupNeverOverlapsLocalMonitors()
    {
        Box[] monitors = [new(0, 0, 1440, 900), new(1440, 0, 1920, 1080)];
        (int?, Box)[] group = [(0, new Box(1000, 950, 1600, 900)), (1, new Box(2600, 950, 1600, 900))];
        var snapped = KvmLayout.SnapGroup(monitors, group)!.Value;
        var moved = group.Select(g => g.Item2 with { X = g.Item2.X + snapped.Dx, Y = g.Item2.Y + snapped.Dy }).ToList();
        Assert.DoesNotContain(moved, r => monitors.Any(m => m.Overlaps(r)));
        Assert.Contains(snapped.Layout.Remote, moved);
    }

    [Fact]
    public void GroupNeedsFrames() =>
        Assert.Null(KvmLayout.Group([new DisplayInfo(0, "A", 1920, 1080, true)], 900, null, 0, 0));

    [Fact]
    public void DisplayFrameRoundTripAndOldLayoutDecodes()
    {
        var info = new DisplayInfo(1, "Ekran 2", 3840, 2160, false) { Frame = new Box(-1920, -200, 1920, 1080) };
        // Jak w prawdziwej rozmowie: zapis do tekstu i odczyt.
        var sent = new System.Text.Json.Nodes.JsonObject { ["list"] = new System.Text.Json.Nodes.JsonArray(info.ToJson()) }.ToJsonString();
        Assert.Equal(info, DisplayInfo.ParseList(System.Text.Json.Nodes.JsonNode.Parse(sent)!.AsObject()).Single());
        var bad = System.Text.Json.Nodes.JsonNode.Parse("""{"list":[{"id":0,"name":"A","w":1,"h":1,"main":true,"frame":[0,0,0,5]}]}""")!.AsObject();
        Assert.Null(DisplayInfo.ParseList(bad).Single().Frame);
        var old = System.Text.Json.JsonSerializer.Deserialize<KvmLayout>("""{"Monitor":{"X":0,"Y":0,"W":1440,"H":900},"Edge":1,"Remote":{"X":1440,"Y":0,"W":1600,"H":900}}""");
        Assert.Null(old!.Display);
    }

    [Fact]
    public void SharedGeometryWithTwoDisplays()
    {
        Box entry = new(0, 0, 1920, 1080), second = new(1920, 200, 1280, 720);
        Box[] displays = [entry, second];
        Assert.Null(SharedGeometry.Leave(ScreenEdge.Right, entry, displays, 2000, 500));
        Assert.Equal(0.25, SharedGeometry.Leave(ScreenEdge.Left, entry, displays, -1, 270)!.Value, 3);
        Assert.Null(SharedGeometry.Leave(ScreenEdge.Left, entry, displays, 500, 500));
        Assert.Equal((1919, 100), SharedGeometry.Clamp(1950, 100, 1910, 100, displays));
        Assert.Equal((1950, 300), SharedGeometry.Clamp(1950, 300, 1910, 300, displays));
    }

    [Fact]
    public void EdgeGateWithoutProtectionAllowsAtOnce()
    {
        var gate = new EdgeGate();
        Assert.True(gate.Allows(KvmLayout.Whole(new Box(0, 0, 1920, 1080), ScreenEdge.Right), 1919, 0));
    }

    [Fact]
    public void EdgeGateDeadCorners()
    {
        var gate = new EdgeGate(cornerMargin: EdgeGate.Corner);
        var layout = KvmLayout.Whole(new Box(0, 0, 1920, 1080), ScreenEdge.Right);
        Assert.False(gate.Allows(layout, 1919, 5));
        Assert.False(gate.Allows(layout, 1919, 1070));
        Assert.True(gate.Allows(layout, 1919, 540));
        var top = KvmLayout.Whole(new Box(0, 0, 1920, 1080), ScreenEdge.Top);
        Assert.False(gate.Allows(top, 1900, 0));
        Assert.True(gate.Allows(top, 900, 0));
    }

    [Fact]
    public void EdgeGateNeedsPushForDelay()
    {
        var gate = new EdgeGate(delay: 0.3);
        var layout = KvmLayout.Whole(new Box(0, 0, 1920, 1080), ScreenEdge.Right);
        var start = new DateTime(2026, 12, 18, 12, 0, 0, DateTimeKind.Utc);
        bool At(double s) => gate.Allows(layout, 1919, 500, start.AddSeconds(s));
        Assert.False(At(0));
        Assert.False(At(0.1));
        Assert.False(At(0.2));
        Assert.True(At(0.31));
        // Przerwa w dociskaniu: odliczanie od nowa.
        Assert.False(At(2));
        Assert.False(At(2.6));
        Assert.False(At(2.7));
        Assert.True(At(2.95));
    }
}
