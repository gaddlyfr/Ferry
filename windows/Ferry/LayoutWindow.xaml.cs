using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using Ferry.Core;

namespace Ferry;

/// <summary>Układ ekranów dla wspólnej myszy: drugi komputer przeciągany i przyklejany do wolnej krawędzi monitora.</summary>
public partial class LayoutWindow : Window
{
    private readonly AppModel _model;
    private readonly DeviceVM _device;
    private readonly List<Box> _monitors = AppModel.MonitorBoxes();
    private readonly Box _primary;
    private KvmLayout _layout;
    private double _scale, _offsetX, _offsetY;
    // Monitory drugiego komputera w pikselach tego pulpitu, przesuwane razem (od 1.8.7; starsza wersja — jeden prostokąt).
    private List<(int? Id, Box Box, bool Main)> _screens = [];
    private readonly List<(Border Element, double Left, double Top)> _remotes = [];
    private Point _grab;
    private bool _dragging;

    public LayoutWindow(AppModel model, DeviceVM device)
    {
        _model = model;
        _device = device;
        InitializeComponent();
        WindowTheme.Apply(this);
        var p = System.Windows.Forms.Screen.PrimaryScreen!.Bounds;
        _primary = new Box(p.X, p.Y, p.Width, p.Height);
        // Na start: zapisany układ albo drugi komputer (16:10, wysokość głównego) po prawej od pulpitu.
        var size = (W: _primary.H * 16 / 10, H: _primary.H);
        _layout = model.HasCustomKvmLayout(device.Id) ? model.CurrentKvmLayout(device.Id) : Place(size, model.CurrentKvmLayout(device.Id).Edge);
        _screens = [(_layout.Display, _layout.Remote, true)];
        Title = $"Układ ekranów — {device.Name}";
        Loaded += async (_, _) =>
        {
            Draw();
            if (await model.RemoteDisplaysAsync(device) is not { Count: > 0 } displays) return;
            var remoteMain = displays.FirstOrDefault(d => d.Main) ?? displays[0];
            // Wszystkie monitory drugiego komputera w prawdziwym ułożeniu; skala: jego główny = wysokość naszego głównego.
            var anchor = _layout.Display is { } id ? displays.FirstOrDefault(d => d.Id == id) : null;
            int mainHeight = anchor?.Frame is { H: > 0 } af && remoteMain.Frame is { } mf
                ? (int)Math.Round(_layout.Remote.H * (double)mf.H / af.H) : _primary.H;
            if (KvmLayout.Group(displays, mainHeight, anchor?.Id, _layout.Remote.X, _layout.Remote.Y) is { } group
                && KvmLayout.SnapGroup(_monitors, group) is { } snapped)
            {
                _layout = snapped.Layout;
                _screens = group.Select((g, i) => (g.Id, g.Box with { X = g.Box.X + snapped.Dx, Y = g.Box.Y + snapped.Dy }, displays[i].Main)).ToList();
            }
            else if (remoteMain is { Width: > 0, Height: > 0 })
            {
                // Starsza wersja bez położeń: jeden prostokąt w proporcjach głównego ekranu.
                int h = _layout.Remote.H, w = (int)Math.Round(h * (double)remoteMain.Width / remoteMain.Height);
                if (KvmLayout.Snap(_monitors, _layout.Remote with { W = w }) is { } resized)
                {
                    _layout = resized;
                    _screens = [(null, resized.Remote, true)];
                }
            }
            Draw();
        };
    }

    /// <summary>Prostokąt drugiego komputera przy krawędzi całego pulpitu (wyśrodkowany) → przyklejony.</summary>
    private KvmLayout Place((int W, int H) size, ScreenEdge edge)
    {
        int left = _monitors.Min(m => m.X), top = _monitors.Min(m => m.Y), right = _monitors.Max(m => m.Right), bottom = _monitors.Max(m => m.Bottom);
        var box = edge switch
        {
            ScreenEdge.Left => new Box(left - size.W, _primary.Y, size.W, size.H),
            ScreenEdge.Top => new Box(_primary.X, top - size.H, size.W, size.H),
            ScreenEdge.Bottom => new Box(_primary.X, bottom, size.W, size.H),
            _ => new Box(right, _primary.Y, size.W, size.H),
        };
        return KvmLayout.Snap(_monitors, box) ?? KvmLayout.Whole(_primary, ScreenEdge.Right);
    }

    // ------------------------------------------------------------------ rysowanie

    private void Draw()
    {
        Board.Children.Clear();
        var all = _monitors.Append(_layout.Remote).Concat(_screens.Select(s => s.Box)).ToList();
        int left = all.Min(b => b.X), top = all.Min(b => b.Y), right = all.Max(b => b.Right), bottom = all.Max(b => b.Bottom);
        // Zapas wokół, żeby było gdzie przeciągać.
        double margin = Math.Max(_layout.Remote.W, _layout.Remote.H) * 0.35;
        double worldW = right - left + 2 * margin, worldH = bottom - top + 2 * margin;
        _scale = Math.Min(Board.Width / worldW, Board.Height / worldH);
        _offsetX = (Board.Width - (right - left) * _scale) / 2 - left * _scale;
        _offsetY = (Board.Height - (bottom - top) * _scale) / 2 - top * _scale;

        int number = 1;
        foreach (var m in _monitors.OrderByDescending(m => m == _primary).ThenBy(m => m.X))
        {
            var label = new TextBlock
            {
                TextAlignment = TextAlignment.Center, VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center,
                Foreground = (Brush)FindResource("TextDim"), FontSize = 12,
            };
            label.Inlines.Add(new System.Windows.Documents.Run($"{number++}") { FontSize = 20, FontWeight = FontWeights.SemiBold, Foreground = (Brush)FindResource("Text") });
            label.Inlines.Add(new System.Windows.Documents.LineBreak());
            label.Inlines.Add(new System.Windows.Documents.Run(m == _primary ? "Główny" : "Monitor"));
            label.Inlines.Add(new System.Windows.Documents.LineBreak());
            label.Inlines.Add(new System.Windows.Documents.Run($"{m.W}×{m.H}") { FontSize = 11, Foreground = (Brush)FindResource("TextFaint") });
            Add(new Border
            {
                Background = (Brush)FindResource("Elevated"), BorderBrush = (Brush)FindResource("BorderStrong"), BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(6), Child = label,
            }, m, inset: 2);
        }

        // Wspólny odcinek krawędzi — tędy przejdzie kursor.
        var (start, end) = _layout.Segment;
        var (x1, y1, x2, y2) = _layout.Edge switch
        {
            ScreenEdge.Right => (_layout.Monitor.Right, start, _layout.Monitor.Right, end),
            ScreenEdge.Left => (_layout.Monitor.X, start, _layout.Monitor.X, end),
            ScreenEdge.Top => (start, _layout.Monitor.Y, end, _layout.Monitor.Y),
            _ => (start, _layout.Monitor.Bottom, end, _layout.Monitor.Bottom),
        };

        _remotes.Clear();
        foreach (var screen in _screens)
        {
            bool touching = screen.Box == _layout.Remote;
            var name = new TextBlock
            {
                TextAlignment = TextAlignment.Center, VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center,
                Foreground = (Brush)FindResource("AccentLight"), FontSize = 12, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(6),
            };
            if (screen.Main)
            {
                name.Inlines.Add(new System.Windows.Documents.Run(_device.Glyph) { FontFamily = (FontFamily)FindResource("Icons"), FontSize = 20 });
                name.Inlines.Add(new System.Windows.Documents.LineBreak());
                name.Inlines.Add(new System.Windows.Documents.Run(_device.Name) { FontWeight = FontWeights.SemiBold, Foreground = (Brush)FindResource("Text") });
            }
            if (_screens.Count > 1)
            {
                if (screen.Main) name.Inlines.Add(new System.Windows.Documents.LineBreak());
                name.Inlines.Add(new System.Windows.Documents.Run(screen.Main ? "Główny" : $"Ekran {(screen.Id ?? 0) + 1}")
                    { FontSize = 11, Foreground = (Brush)FindResource("TextDim") });
            }
            var element = new Border
            {
                Background = (Brush)FindResource("AccentSoft"), BorderBrush = (Brush)FindResource("Accent"), BorderThickness = new Thickness(touching ? 2 : 1),
                Opacity = touching ? 1 : 0.75, CornerRadius = new CornerRadius(6), Child = name, Cursor = Cursors.SizeAll, ToolTip = "Przeciągnij",
            };
            element.MouseLeftButtonDown += OnGrab;
            element.MouseMove += OnDrag;
            element.MouseLeftButtonUp += OnDrop;
            Add(element, screen.Box, inset: 2);
            _remotes.Add((element, Canvas.GetLeft(element), Canvas.GetTop(element)));
        }
        Board.Children.Add(new Line
        {
            X1 = X(x1), Y1 = Y(y1), X2 = X(x2), Y2 = Y(y2), Stroke = (Brush)FindResource("Accent"), StrokeThickness = 4,
            StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round, IsHitTestVisible = false,
        });

        var side = _layout.Edge switch { ScreenEdge.Left => "po lewej", ScreenEdge.Right => "po prawej", ScreenEdge.Top => "nad", _ => "pod" };
        Hint.Text = $"{_device.Name} {side} {(_layout.Monitor == _primary ? "ekranu głównego" : "tego monitora")} · wspólny fragment: {end - start} px";
    }

    private double X(double x) => _offsetX + x * _scale;
    private double Y(double y) => _offsetY + y * _scale;

    private void Add(FrameworkElement element, Box box, double inset)
    {
        element.Width = Math.Max(4, box.W * _scale - 2 * inset);
        element.Height = Math.Max(4, box.H * _scale - 2 * inset);
        Canvas.SetLeft(element, X(box.X) + inset);
        Canvas.SetTop(element, Y(box.Y) + inset);
        Board.Children.Add(element);
    }

    // ------------------------------------------------------------------ przeciąganie

    private void OnGrab(object sender, MouseButtonEventArgs e)
    {
        if (sender is not Border element) return;
        _dragging = true;
        _grab = e.GetPosition(Board);
        element.CaptureMouse();
        e.Handled = true;
    }

    private void OnDrag(object sender, MouseEventArgs e)
    {
        if (!_dragging) return;
        var p = e.GetPosition(Board);
        // Cała grupa monitorów drugiego komputera jedzie razem.
        foreach (var (element, left, top) in _remotes)
        {
            Canvas.SetLeft(element, left + p.X - _grab.X);
            Canvas.SetTop(element, top + p.Y - _grab.Y);
        }
    }

    private void OnDrop(object sender, MouseButtonEventArgs e)
    {
        if (!_dragging || sender is not Border element) return;
        _dragging = false;
        element.ReleaseMouseCapture();
        // Z powrotem na piksele pulpitu i przyklejenie całej grupy do najbliższej wolnej krawędzi.
        var p = e.GetPosition(Board);
        int dx = (int)Math.Round((p.X - _grab.X) / _scale), dy = (int)Math.Round((p.Y - _grab.Y) / _scale);
        var moved = _screens.Select(s => (s.Id, s.Box with { X = s.Box.X + dx, Y = s.Box.Y + dy })).ToList();
        if (KvmLayout.SnapGroup(_monitors, moved) is { } snapped)
        {
            _layout = snapped.Layout;
            _screens = moved.Select((m, i) => (m.Id, m.Item2 with { X = m.Item2.X + snapped.Dx, Y = m.Item2.Y + snapped.Dy }, _screens[i].Main)).ToList();
        }
        Draw();
    }

    private void OnSave(object sender, RoutedEventArgs e)
    {
        _model.SaveKvmLayout(_device.Id, _layout);
        Close();
    }

    private void OnReset(object sender, RoutedEventArgs e)
    {
        _model.SaveKvmLayout(_device.Id, null);
        Close();
    }
}
