using System.Globalization;
using System.Numerics;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using Ferry.Core;

namespace Ferry;

/// <summary>Sieć 3D (jak SceneKit na Macu): własny rzut perspektywiczny na DrawingContext — świecące kulki z koroną w kolorze,
/// linie jedną geometrią, napisy przy tym komputerze, komputerach, folderach i grupach, powolny obrót, obracanie myszą,
/// kółko = przybliżenie, kulki „przesyłania w toku”. 30 kl./s; nic nie liczy, gdy okno jest niewidoczne.</summary>
public sealed class GraphCanvas : FrameworkElement
{
    private NetworkGraph _graph = NetworkGraph.Build("", [], [], []);
    private readonly ForceLayout _layout = new();
    private float _yaw, _pitch = -0.18f, _distance = 230;
    private const float FieldOfView = 50 * MathF.PI / 180;
    private Point? _press;
    private Point _last;
    private bool _dragged;
    private string? _selected;
    private TimeSpan _lastFrame;
    private float _phase;
    private Dictionary<string, bool> _active = new();
    private readonly Dictionary<(int Hex, int Alpha), (Brush Ball, Brush Halo)> _brushes = new();
    private readonly Dictionary<string, FormattedText> _labels = new();
    private (Vector2 P, float Scale, float Depth)[] _projected = [];

    public bool Spinning { get; set; } = true;
    public event Action<string?>? Selected;

    public GraphCanvas()
    {
        ClipToBounds = true;
        Focusable = true;
        IsVisibleChanged += (_, _) => UpdateTimer();
        Loaded += (_, _) => UpdateTimer();
        Unloaded += (_, _) => CompositionTarget.Rendering -= OnFrame;
    }

    public void SetGraph(NetworkGraph graph)
    {
        _graph = graph;
        _layout.Update(graph);
        if (_layout.Positions.Length > 0 && _graph.Nodes.Count > 0 && _settledOnce == false)
        {
            // Przed pierwszym pokazaniem kilka kroków, żeby nie było „wybuchu”.
            _layout.Settle(120);
            _settledOnce = true;
        }
        _labels.Clear();
        InvalidateVisual();
    }

    private bool _settledOnce;

    public void SetActive(Dictionary<string, bool> active) => _active = active;

    public void Select(string? id)
    {
        _selected = id;
        InvalidateVisual();
    }

    private bool _subscribed;

    private void UpdateTimer()
    {
        var want = IsVisible && IsLoaded;
        if (want == _subscribed) return;
        _subscribed = want;
        if (want) CompositionTarget.Rendering += OnFrame; else CompositionTarget.Rendering -= OnFrame;
    }

    private void OnFrame(object? sender, EventArgs e)
    {
        if (e is not RenderingEventArgs r || r.RenderingTime - _lastFrame < TimeSpan.FromMilliseconds(32)) return;
        _lastFrame = r.RenderingTime;
        // Okno zminimalizowane — nic nie liczymy (bateria).
        if (Window.GetWindow(this) is { WindowState: WindowState.Minimized }) return;
        var moved = false;
        if (_layout.Step())
        {
            _layout.Step(); // dwa kroki na klatkę — układ ustala się szybko
            moved = true;
        }
        if (Spinning && _press == null) { _yaw += 0.0024f; moved = true; }
        if (_active.Count > 0)
        {
            _phase = (_phase + 0.02f) % 1;
            moved = true;
        }
        if (moved) InvalidateVisual();
    }

    // ------------------------------------------------------------------ rysowanie

    private Vector3 Rotate(Vector3 p)
    {
        float cy = MathF.Cos(_yaw), sy = MathF.Sin(_yaw), cp = MathF.Cos(_pitch), sp = MathF.Sin(_pitch);
        var x = p.X * cy + p.Z * sy;
        var z = -p.X * sy + p.Z * cy;
        var y = p.Y * cp - z * sp;
        z = p.Y * sp + z * cp;
        return new Vector3(x, y, z);
    }

    /// <summary>Rzut: kamera na osi Z w odległości <see cref="_distance"/>, pole widzenia 50° jak na Macu.</summary>
    private (Vector2 P, float Scale, float Depth) Project(Vector3 world)
    {
        var p = Rotate(world);
        var focal = (float)(ActualHeight / 2 / Math.Tan(FieldOfView / 2));
        var depth = _distance - p.Z;
        if (depth < 1) depth = 1;
        var scale = focal / depth;
        return (new Vector2((float)ActualWidth / 2 + p.X * scale, (float)ActualHeight / 2 - p.Y * scale), scale, depth);
    }

    private static Color ColorOf(int hex, double alpha = 1) =>
        Color.FromArgb((byte)(alpha * 255), (byte)(hex >> 16), (byte)(hex >> 8), (byte)hex);

    /// <summary>Kulka (jasny środek → kolor) i korona (miękka tarcza: 0.32 → 0 na brzegu) — wspólne pędzle na kolor.</summary>
    private (Brush Ball, Brush Halo) Brushes(int hex, double alpha)
    {
        var key = (hex, (int)(alpha * 100));
        if (_brushes.TryGetValue(key, out var cached)) return cached;
        var ball = new RadialGradientBrush { GradientOrigin = new Point(0.38, 0.34), Center = new Point(0.45, 0.42), RadiusX = 0.62, RadiusY = 0.62 };
        ball.GradientStops.Add(new GradientStop(ColorOf(GraphPalette.Lighter(hex, 0.55), alpha), 0));
        ball.GradientStops.Add(new GradientStop(ColorOf(hex, alpha), 0.55));
        ball.GradientStops.Add(new GradientStop(ColorOf(GraphPalette.Mix(hex, 0, 0.25), alpha), 1));
        ball.Freeze();
        var halo = new RadialGradientBrush();
        halo.GradientStops.Add(new GradientStop(ColorOf(hex, 0.32 * alpha), 0));
        halo.GradientStops.Add(new GradientStop(ColorOf(hex, 0.10 * alpha), 0.22));
        halo.GradientStops.Add(new GradientStop(ColorOf(hex, 0.02 * alpha), 0.55));
        halo.GradientStops.Add(new GradientStop(ColorOf(hex, 0), 1));
        halo.Freeze();
        return _brushes[key] = (ball, halo);
    }

    public static float Radius(GraphNode node) => node.Kind switch
    {
        GraphKind.Me => 5.5f,
        GraphKind.Device => node.Paired ? 4.2f : 3.2f,
        GraphKind.Folder => node.Top ? 3.2f : 1.5f + MathF.Min(1.5f, MathF.Log10(Math.Max(node.ItemCount, 1)) * 0.8f),
        GraphKind.SyncFile => 0.75f + MathF.Min(0.65f, MathF.Log10(Math.Max(node.Size, 1)) / 10),
        GraphKind.Group => 3.6f,
        _ => 0.95f,
    };

    private static float Corona(GraphNode node) => node.Kind == GraphKind.Me ? 3.0f : node.IsFile ? 2.2f : 2.4f;

    private static readonly Pen LinePen = Freeze(new Pen(new SolidColorBrush(Color.FromArgb(97, 0xA8, 0xAD, 0xE6)), 1));
    private static readonly Pen SelectPen = Freeze(new Pen(new SolidColorBrush(Color.FromArgb(230, 255, 255, 255)), 1.5));
    private static readonly Brush LabelBrush = Freeze(new SolidColorBrush(Color.FromArgb(230, 235, 235, 235)));
    private static readonly Typeface LabelFace = new(new FontFamily("Segoe UI Variable Text, Segoe UI"), FontStyles.Normal, FontWeights.Medium, FontStretches.Normal);

    private static T Freeze<T>(T freezable) where T : Freezable
    {
        freezable.Freeze();
        return freezable;
    }

    protected override void OnRender(DrawingContext dc)
    {
        dc.DrawRectangle(new SolidColorBrush(ColorOf(GraphPalette.Background)), null, new Rect(0, 0, ActualWidth, ActualHeight));
        var nodes = _graph.Nodes;
        var positions = _layout.Positions;
        if (nodes.Count == 0 || positions.Length != nodes.Count || ActualWidth < 10) return;
        if (_projected.Length != nodes.Count) _projected = new (Vector2, float, float)[nodes.Count];
        for (int i = 0; i < nodes.Count; i++) _projected[i] = Project(positions[i]);

        // Linie — jedna geometria.
        var lines = new StreamGeometry();
        using (var g = lines.Open())
        {
            foreach (var link in _graph.Links)
            {
                var (a, b) = (_projected[link.A].P, _projected[link.B].P);
                g.BeginFigure(new Point(a.X, a.Y), false, false);
                g.LineTo(new Point(b.X, b.Y), true, false);
            }
        }
        lines.Freeze();
        dc.DrawGeometry(null, LinePen, lines);

        // Kulki od najdalszej (malarz).
        var order = Enumerable.Range(0, nodes.Count).OrderByDescending(i => _projected[i].Depth).ToArray();
        foreach (var i in order)
        {
            var node = nodes[i];
            var (p, scale, _) = _projected[i];
            var offline = _graph.IsOffline(node.DeviceId);
            var (ball, halo) = Brushes(GraphPalette.Hex(node, _graph), offline ? 0.6 : 1);
            var r = Radius(node) * scale * (node.Id == _selected ? 1.7f : 1);
            var center = new Point(p.X, p.Y);
            var h = r * Corona(node);
            dc.DrawEllipse(halo, null, center, h, h);
            dc.DrawEllipse(ball, null, center, r, r);
            if (node.Id == _selected) dc.DrawEllipse(null, SelectPen, center, r + 3, r + 3);
        }

        // Przesyłanie w toku: po trzy jasne kulki wzdłuż połączenia (do tego komputera albo od niego).
        foreach (var (deviceId, incoming) in _active)
        {
            if (_layout.PositionOf("dev:" + deviceId) is not { } device) continue;
            for (int k = 0; k < 3; k++)
            {
                var t = (_phase + k / 3f) % 1;
                var world = incoming ? device + (Vector3.Zero - device) * t : device * t;
                var (p, scale, _) = Project(world);
                var (ball, halo) = Brushes(GraphPalette.Packet, 1);
                dc.DrawEllipse(halo, null, new Point(p.X, p.Y), 1.1 * scale * 2.4, 1.1 * scale * 2.4);
                dc.DrawEllipse(ball, null, new Point(p.X, p.Y), 1.1 * scale, 1.1 * scale);
            }
        }

        // Napisy zawsze na wierzchu: ten komputer, komputery, wierzchołki folderów, grupy.
        var dpi = VisualTreeHelper.GetDpi(this).PixelsPerDip;
        for (int i = 0; i < nodes.Count; i++)
        {
            var node = nodes[i];
            if (!(node.Kind is GraphKind.Me or GraphKind.Device or GraphKind.Group || node.Kind == GraphKind.Folder && node.Top)) continue;
            if (!_labels.TryGetValue(node.Id, out var text))
            {
                var label = node.Label.Length > 40 ? node.Label[..40] : node.Label;
                text = new FormattedText(label, CultureInfo.CurrentCulture, FlowDirection.LeftToRight, LabelFace, 11, LabelBrush, dpi);
                _labels[node.Id] = text;
            }
            var (p, scale, _) = _projected[i];
            var r = Radius(node) * scale * (node.Id == _selected ? 1.7f : 1);
            dc.DrawText(text, new Point(p.X - text.Width / 2, p.Y - r - 4 - text.Height));
        }
    }

    // ------------------------------------------------------------------ mysz

    protected override void OnMouseLeftButtonDown(MouseButtonEventArgs e)
    {
        _press = _last = e.GetPosition(this);
        _dragged = false;
        CaptureMouse();
        Focus();
        e.Handled = true;
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        if (_press is not { } start || e.LeftButton != MouseButtonState.Pressed) return;
        var now = e.GetPosition(this);
        if ((now - start).Length > 4) _dragged = true;
        _yaw += (float)(now.X - _last.X) * 0.008f;
        _pitch = Math.Clamp(_pitch + (float)(now.Y - _last.Y) * 0.008f, -1.45f, 1.45f);
        _last = now;
        InvalidateVisual();
    }

    protected override void OnMouseLeftButtonUp(MouseButtonEventArgs e)
    {
        ReleaseMouseCapture();
        var wasDrag = _dragged;
        _press = null;
        if (wasDrag) return;
        // Klik = najbliższa kulka pod kursorem (z przodu).
        var point = e.GetPosition(this);
        string? hit = null;
        var best = float.MaxValue;
        for (int i = 0; i < _projected.Length && i < _graph.Nodes.Count; i++)
        {
            var (p, scale, depth) = _projected[i];
            var r = Math.Max(Radius(_graph.Nodes[i]) * scale, 5);
            var d = Vector2.Distance(p, new Vector2((float)point.X, (float)point.Y));
            if (d <= r + 2 && depth < best)
            {
                best = depth;
                hit = _graph.Nodes[i].Id;
            }
        }
        Select(hit);
        Selected?.Invoke(hit);
    }

    protected override void OnMouseWheel(MouseWheelEventArgs e)
    {
        _distance = Math.Clamp(_distance * (e.Delta > 0 ? 0.9f : 1.1f), 40, 1200);
        InvalidateVisual();
        e.Handled = true;
    }
}
