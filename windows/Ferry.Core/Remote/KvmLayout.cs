namespace Ferry.Core;

/// <summary>Prostokąt w pikselach pulpitu (wszystkie monitory razem).</summary>
public readonly record struct Box(int X, int Y, int W, int H)
{
    public int Right => X + W;
    public int Bottom => Y + H;
    public bool Overlaps(Box o) => X < o.Right && o.X < Right && Y < o.Bottom && o.Y < Bottom;
}

/// <summary>
/// Wspólna mysz z układem ekranów: drugi komputer (<see cref="Remote"/>) przyłożony do krawędzi <see cref="Edge"/>
/// jednego monitora (<see cref="Monitor"/>). Kursor przechodzi tylko przez wspólny odcinek tych krawędzi.
/// </summary>
public sealed record KvmLayout(Box Monitor, ScreenEdge Edge, Box Remote)
{
    /// <summary>Najmniejszy wspólny odcinek krawędzi (px), żeby dało się przez niego przejechać.</summary>
    public const int MinOverlap = 40;

    /// <summary>Stary sposób (cały pulpit, jedna krawędź): drugi komputer tej samej wielkości wzdłuż krawędzi.</summary>
    public static KvmLayout Whole(Box desktop, ScreenEdge edge) => new(desktop, edge, edge switch
    {
        ScreenEdge.Right => desktop with { X = desktop.Right },
        ScreenEdge.Left => desktop with { X = desktop.X - desktop.W },
        ScreenEdge.Top => desktop with { Y = desktop.Y - desktop.H },
        _ => desktop with { Y = desktop.Bottom },
    });

    private bool Vertical => Edge is ScreenEdge.Left or ScreenEdge.Right;

    /// <summary>Wspólny odcinek krawędzi monitora i drugiego komputera [Start, End) w osi wzdłuż krawędzi.</summary>
    public (int Start, int End) Segment => Vertical
        ? (Math.Max(Monitor.Y, Remote.Y), Math.Min(Monitor.Bottom, Remote.Bottom))
        : (Math.Max(Monitor.X, Remote.X), Math.Min(Monitor.Right, Remote.Right));

    /// <summary>Kursor w punkcie (x, y) dotknął krawędzi we wspólnym odcinku → pozycja 0…1 wzdłuż krawędzi drugiego komputera.</summary>
    public double? Exit(int x, int y)
    {
        var (start, end) = Segment;
        bool atEdge = Edge switch
        {
            ScreenEdge.Right => x >= Monitor.Right - 1 && y >= Monitor.Y && y < Monitor.Bottom,
            ScreenEdge.Left => x <= Monitor.X && y >= Monitor.Y && y < Monitor.Bottom,
            ScreenEdge.Top => y <= Monitor.Y && x >= Monitor.X && x < Monitor.Right,
            _ => y >= Monitor.Bottom - 1 && x >= Monitor.X && x < Monitor.Right,
        };
        if (!atEdge) return null;
        int along = Vertical ? y : x;
        if (along < start || along >= end) return null;
        return Vertical ? (along - Remote.Y) / (double)Remote.H : (along - Remote.X) / (double)Remote.W;
    }

    /// <summary>Kursor wraca z drugiego komputera w pozycji 0…1 → punkt przy krawędzi (odsunięty o inset), w obrębie wspólnego odcinka.</summary>
    public (int X, int Y) Entry(double position, int inset)
    {
        var (start, end) = Segment;
        int along = Vertical ? Remote.Y + (int)(Math.Clamp(position, 0, 1) * Remote.H) : Remote.X + (int)(Math.Clamp(position, 0, 1) * Remote.W);
        along = Math.Clamp(along, start, Math.Max(start, end - 1));
        return Edge switch
        {
            ScreenEdge.Right => (Monitor.Right - 1 - inset, along),
            ScreenEdge.Left => (Monitor.X + inset, along),
            ScreenEdge.Top => (along, Monitor.Y + inset),
            _ => (along, Monitor.Bottom - 1 - inset),
        };
    }

    /// <summary>
    /// Przykłada prostokąt drugiego komputera do najbliższej wolnej krawędzi któregoś monitora (jak w ustawieniach ekranów).
    /// Nie może nachodzić na żaden monitor i musi mieć z krawędzią co najmniej <see cref="MinOverlap"/> px wspólnego.
    /// </summary>
    public static KvmLayout? Snap(IReadOnlyList<Box> monitors, Box remote)
    {
        KvmLayout? best = null;
        double bestDistance = double.MaxValue;
        foreach (var m in monitors)
        {
            foreach (var edge in new[] { ScreenEdge.Left, ScreenEdge.Right, ScreenEdge.Top, ScreenEdge.Bottom })
            {
                Box candidate;
                if (edge is ScreenEdge.Left or ScreenEdge.Right)
                {
                    int lo = m.Y - remote.H + MinOverlap, hi = m.Bottom - MinOverlap;
                    if (lo > hi) continue;
                    int y = Math.Clamp(remote.Y, lo, hi);
                    candidate = remote with { X = edge == ScreenEdge.Right ? m.Right : m.X - remote.W, Y = y };
                }
                else
                {
                    int lo = m.X - remote.W + MinOverlap, hi = m.Right - MinOverlap;
                    if (lo > hi) continue;
                    int x = Math.Clamp(remote.X, lo, hi);
                    candidate = remote with { Y = edge == ScreenEdge.Bottom ? m.Bottom : m.Y - remote.H, X = x };
                }
                if (monitors.Any(o => o.Overlaps(candidate))) continue;
                double dx = candidate.X - remote.X, dy = candidate.Y - remote.Y, distance = dx * dx + dy * dy;
                if (distance < bestDistance)
                {
                    bestDistance = distance;
                    best = new KvmLayout(m, edge, candidate);
                }
            }
        }
        return best;
    }
}
