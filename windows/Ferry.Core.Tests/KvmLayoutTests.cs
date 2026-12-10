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
}
