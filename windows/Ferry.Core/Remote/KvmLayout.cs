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

    /// <summary>
    /// Ekran drugiego komputera (id z <c>displays</c>), którego krawędź styka się z <see cref="Monitor"/> — <see cref="Remote"/>
    /// to jego prostokąt. null = drugi komputer jako jeden prostokąt (starsza wersja albo nieznane ekrany).
    /// </summary>
    public int? Display { get; init; }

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

    /// <summary>
    /// Monitory drugiego komputera (id + prostokąt w tych samych współrzędnych co <paramref name="monitors"/>) przesuwane razem.
    /// Najbliższe położenie, w którym któryś z nich przylega do wolnej krawędzi któregoś monitora, a żaden nie nachodzi
    /// na monitory. Zwraca układ (z <see cref="Display"/> = przylegający ekran) i przesunięcie całej grupy. 1:1 ze Swiftem.
    /// </summary>
    public static (KvmLayout Layout, int Dx, int Dy)? SnapGroup(IReadOnlyList<Box> monitors, IReadOnlyList<(int? Id, Box Box)> group)
    {
        (KvmLayout Layout, int Dx, int Dy)? best = null;
        double bestDistance = double.MaxValue;
        foreach (var (id, box) in group)
        {
            foreach (var m in monitors)
            {
                foreach (var edge in new[] { ScreenEdge.Left, ScreenEdge.Right, ScreenEdge.Top, ScreenEdge.Bottom })
                {
                    Box candidate;
                    if (edge is ScreenEdge.Left or ScreenEdge.Right)
                    {
                        int lo = m.Y - box.H + MinOverlap, hi = m.Bottom - MinOverlap;
                        if (lo > hi) continue;
                        candidate = box with { X = edge == ScreenEdge.Right ? m.Right : m.X - box.W, Y = Math.Clamp(box.Y, lo, hi) };
                    }
                    else
                    {
                        int lo = m.X - box.W + MinOverlap, hi = m.Right - MinOverlap;
                        if (lo > hi) continue;
                        candidate = box with { Y = edge == ScreenEdge.Bottom ? m.Bottom : m.Y - box.H, X = Math.Clamp(box.X, lo, hi) };
                    }
                    int dx = candidate.X - box.X, dy = candidate.Y - box.Y;
                    if (group.Any(g => monitors.Any(o => o.Overlaps(g.Box with { X = g.Box.X + dx, Y = g.Box.Y + dy })))) continue;
                    double distance = (double)dx * dx + (double)dy * dy;
                    if (distance < bestDistance)
                    {
                        bestDistance = distance;
                        best = (new KvmLayout(m, edge, candidate) { Display = id }, dx, dy);
                    }
                }
            }
        }
        return best;
    }

    /// <summary>
    /// Monitory drugiego komputera w skali tego (wysokość jego głównego = <paramref name="mainHeight"/>), ustawione tak,
    /// że ekran <paramref name="anchor"/> zaczyna się w (<paramref name="x"/>, <paramref name="y"/>). Bez położeń — null.
    /// </summary>
    public static List<(int? Id, Box Box)>? Group(IReadOnlyList<DisplayInfo> displays, int mainHeight, int? anchor, int x, int y)
    {
        if (displays.Count == 0 || displays.Any(d => d.Frame == null)) return null;
        var main = displays.FirstOrDefault(d => d.Main) ?? displays[0];
        if (main.Frame!.Value.H <= 0) return null;
        double scale = (double)mainHeight / main.Frame.Value.H;
        var origin = (displays.FirstOrDefault(d => d.Id == anchor) ?? main).Frame!.Value;
        return displays.Select(d =>
        {
            var f = d.Frame!.Value;
            return ((int?)d.Id, new Box(x + (int)Math.Round((f.X - origin.X) * scale), y + (int)Math.Round((f.Y - origin.Y) * scale),
                Math.Max(1, (int)Math.Round(f.W * scale)), Math.Max(1, (int)Math.Round(f.H * scale))));
        }).ToList();
    }
}

/// <summary>Geometria wspólnej myszy po stronie sterowanej (kilka ekranów) — 1:1 z <c>SharedGeometry</c> w Swifcie.</summary>
public static class SharedGeometry
{
    private static bool Contains(Box b, double x, double y) => x >= b.X && x < b.Right && y >= b.Y && y < b.Bottom;

    /// <summary>Kursor w (x, y) wyjechał przez krawędź <paramref name="edge"/> ekranu wjazdu → pozycja 0…1; null = zostaje.</summary>
    public static double? Leave(ScreenEdge edge, Box entry, IReadOnlyList<Box> displays, double x, double y)
    {
        if (displays.Any(d => Contains(d, x, y))) return null;
        double? p = edge switch
        {
            ScreenEdge.Left when x < entry.X && y >= entry.Y && y < entry.Bottom => (y - entry.Y) / entry.H,
            ScreenEdge.Right when x >= entry.Right && y >= entry.Y && y < entry.Bottom => (y - entry.Y) / entry.H,
            ScreenEdge.Top when y < entry.Y && x >= entry.X && x < entry.Right => (x - entry.X) / entry.W,
            ScreenEdge.Bottom when y >= entry.Bottom && x >= entry.X && x < entry.Right => (x - entry.X) / entry.W,
            _ => null,
        };
        return p is { } v ? Math.Clamp(v, 0, 1) : null;
    }

    /// <summary>Punkt na którymś ekranie: (x, y), jeśli na nim jest; inaczej przyciśnięty do ekranu, na którym był kursor.</summary>
    public static (int X, int Y) Clamp(double x, double y, double currentX, double currentY, IReadOnlyList<Box> displays)
    {
        if (displays.Any(d => Contains(d, x, y))) return ((int)x, (int)y);
        var home = displays.FirstOrDefault(d => Contains(d, currentX, currentY));
        if (home == default) home = displays.OrderBy(d => Distance(d, currentX, currentY)).FirstOrDefault();
        return ((int)Math.Clamp(x, home.X, home.Right - 1), (int)Math.Clamp(y, home.Y, home.Bottom - 1));
    }

    private static double Distance(Box b, double x, double y)
    {
        double dx = Math.Max(Math.Max(b.X - x, 0), x - b.Right), dy = Math.Max(Math.Max(b.Y - y, 0), y - b.Bottom);
        return dx * dx + dy * dy;
    }
}

/// <summary>Ochrona przed przypadkowym przejściem kursora (jak EdgeGate na Macu): „docisk” do krawędzi i martwe rogi.
/// Używane tylko z wątku haka myszy.</summary>
public sealed class EdgeGate(double delay = 0, int cornerMargin = 0)
{
    /// <summary>Przerwa w dociskaniu dłuższa niż ta zaczyna odliczanie od nowa (sekundy).</summary>
    public const double Pause = 0.25;
    /// <summary>Wielkość martwego rogu, gdy włączone.</summary>
    public const int Corner = 30;

    public double Delay { get; } = delay;
    public int CornerMargin { get; } = cornerMargin;
    private DateTime? _touchedAt, _lastTouch;

    /// <summary>Kursor w (x, y) dotyka krawędzi układu (layout.Exit ≠ null) — czy już może przejść.</summary>
    public bool Allows(KvmLayout layout, int x, int y, DateTime? now = null)
    {
        var t = now ?? DateTime.UtcNow;
        if (CornerMargin > 0)
        {
            bool vertical = layout.Edge is ScreenEdge.Left or ScreenEdge.Right;
            int along = vertical ? y : x;
            var (start, end) = vertical ? (layout.Monitor.Y, layout.Monitor.Bottom) : (layout.Monitor.X, layout.Monitor.Right);
            if (along < start + CornerMargin || along >= end - CornerMargin)
            {
                Reset();
                return false;
            }
        }
        if (Delay <= 0) return true;
        if (_lastTouch is { } last && (t - last).TotalSeconds > Pause) _touchedAt = null;
        _lastTouch = t;
        if (_touchedAt is not { } touched)
        {
            _touchedAt = t;
            return false;
        }
        if ((t - touched).TotalSeconds < Delay) return false;
        Reset();
        return true;
    }

    /// <summary>Kursor odjechał od krawędzi.</summary>
    public void Reset()
    {
        _touchedAt = null;
        _lastTouch = null;
    }
}
