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
    private Border? _remote;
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
        _layout = model.HasCustomKvmLayout ? model.CurrentKvmLayout() : Place(size, model.CurrentKvmLayout().Edge);
        Title = $"Układ ekranów — {device.Name}";
        Loaded += async (_, _) =>
        {
            Draw();
            // Prawdziwe proporcje ekranu drugiego komputera (jeśli je zna).
            if (await model.RemoteMainDisplayAsync(device) is { } main)
            {
                int h = _layout.Remote.H, w = (int)Math.Round(h * (double)main.W / main.H);
                if (KvmLayout.Snap(_monitors, _layout.Remote with { W = w }) is { } resized) _layout = resized;
                Draw();
            }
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
        var all = _monitors.Append(_layout.Remote).ToList();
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

        var name = new TextBlock
        {
            TextAlignment = TextAlignment.Center, VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center,
            Foreground = (Brush)FindResource("AccentLight"), FontSize = 12, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(6),
        };
        name.Inlines.Add(new System.Windows.Documents.Run(_device.Glyph) { FontFamily = (FontFamily)FindResource("Icons"), FontSize = 20 });
        name.Inlines.Add(new System.Windows.Documents.LineBreak());
        name.Inlines.Add(new System.Windows.Documents.Run(_device.Name) { FontWeight = FontWeights.SemiBold, Foreground = (Brush)FindResource("Text") });
        _remote = new Border
        {
            Background = (Brush)FindResource("AccentSoft"), BorderBrush = (Brush)FindResource("Accent"), BorderThickness = new Thickness(1.5),
            CornerRadius = new CornerRadius(6), Child = name, Cursor = Cursors.SizeAll, ToolTip = "Przeciągnij",
        };
        _remote.MouseLeftButtonDown += OnGrab;
        _remote.MouseMove += OnDrag;
        _remote.MouseLeftButtonUp += OnDrop;
        Add(_remote, _layout.Remote, inset: 2);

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
        if (_remote == null) return;
        _dragging = true;
        _grab = e.GetPosition(_remote);
        _remote.CaptureMouse();
        e.Handled = true;
    }

    private void OnDrag(object sender, MouseEventArgs e)
    {
        if (!_dragging || _remote == null) return;
        var p = e.GetPosition(Board);
        Canvas.SetLeft(_remote, p.X - _grab.X);
        Canvas.SetTop(_remote, p.Y - _grab.Y);
    }

    private void OnDrop(object sender, MouseButtonEventArgs e)
    {
        if (!_dragging || _remote == null) return;
        _dragging = false;
        _remote.ReleaseMouseCapture();
        // Z powrotem na piksele pulpitu i przyklejenie do najbliższej wolnej krawędzi.
        double left = (Canvas.GetLeft(_remote) - 2 - _offsetX) / _scale, top = (Canvas.GetTop(_remote) - 2 - _offsetY) / _scale;
        var dropped = _layout.Remote with { X = (int)Math.Round(left), Y = (int)Math.Round(top) };
        if (KvmLayout.Snap(_monitors, dropped) is { } snapped) _layout = snapped;
        Draw();
    }

    private void OnSave(object sender, RoutedEventArgs e)
    {
        _model.SaveKvmLayout(_layout);
        Close();
    }

    private void OnReset(object sender, RoutedEventArgs e)
    {
        _model.SaveKvmLayout(null);
        Close();
    }
}
