using System.IO;
using System.Reflection;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media.Imaging;
using Ferry.Core;

namespace Ferry;

/// <summary>Okno z ekranem drugiego komputera; przy sterowaniu mysz i klawiatura w oknie idą do niego.</summary>
public partial class ViewerWindow : Window
{
    private static readonly PropertyInfo? ExtendedKey = typeof(KeyEventArgs).GetProperty("IsExtendedKey", BindingFlags.NonPublic | BindingFlags.Instance);
    private readonly RemoteScreen _screen;

    private static readonly (string Name, int Width)[] Widths = [("720p", 1280), ("1080p", 1920), ("1440p", 2560), ("Pełna", 3840)];
    private static readonly int[] Rates = [10, 15, 30, 60];
    private static readonly (string Name, double Quality)[] Qualities = [("Niska", 0.4), ("Średnia", 0.6), ("Wysoka", 0.8)];
    private readonly AppModel _model;
    private readonly Queue<DateTime> _frames = new();
    private bool _ready;

    public ViewerWindow(RemoteScreen screen, string name, AppModel model, ScreenSettings settings)
    {
        InitializeComponent();
        _screen = screen;
        _model = model;
        foreach (var (n, _) in Widths) ResolutionBox.Items.Add(n);
        foreach (var r in Rates) FpsBox.Items.Add($"{r} kl./s");
        foreach (var (n, _) in Qualities) QualityBox.Items.Add(n);
        ResolutionBox.SelectedIndex = Math.Max(0, Array.FindIndex(Widths, w => w.Width >= settings.MaxWidth));
        FpsBox.SelectedIndex = Math.Max(0, Array.FindIndex(Rates, r => r >= settings.Fps));
        QualityBox.SelectedIndex = Math.Max(0, Array.FindIndex(Qualities, q => q.Quality >= settings.Quality - 0.01));
        foreach (var box in new[] { ResolutionBox, FpsBox, QualityBox })
        {
            box.IsEnabled = screen.CanConfigure;
            if (!screen.CanConfigure) box.ToolTip = "Drugi komputer ma starszą wersję Ferry — zaktualizuj go.";
        }
        _ready = true;
        Title = screen.Control ? $"{name} — sterowanie" : $"{name} — podgląd";
        if (screen.Width > 0 && screen.Height > 0) Height = Width * screen.Height / screen.Width + 40;
        Closed += (_, _) => screen.Dispose();
        _ = ReceiveAsync();
        if (!screen.Control) return;
        Frame.MouseMove += (_, e) => Send(Position(e));
        Frame.MouseDown += (_, e) =>
        {
            Frame.Focus();
            Frame.CaptureMouse();
            Send(Position(e));
            Send(InputEvent.Press(Button(e.ChangedButton), true));
        };
        Frame.MouseUp += (_, e) =>
        {
            Send(InputEvent.Press(Button(e.ChangedButton), false));
            Frame.ReleaseMouseCapture();
        };
        Frame.MouseWheel += (_, e) => Send(InputEvent.Scroll(0, -e.Delta / 120.0));
        PreviewKeyDown += (_, e) => { Key(e, true); e.Handled = true; };
        PreviewKeyUp += (_, e) => { Key(e, false); e.Handled = true; };
        Loaded += (_, _) => Frame.Focus();
    }

    private async Task ReceiveAsync()
    {
        try
        {
            await _screen.ReceiveFramesAsync(frame =>
            {
                Submit(frame);
                return Task.CompletedTask;
            });
        }
        catch (Exception)
        {
            // koniec połączenia
        }
        await Dispatcher.InvokeAsync(() =>
        {
            Status.Text = "Połączenie zakończone";
            Status.Visibility = Visibility.Visible;
        });
    }

    private ScreenFrame? _pending;
    private int _decoding;

    /// <summary>Dekodowanie w tle; gdy przyjdą dwie klatki naraz, pokazywana jest tylko najnowsza.</summary>
    private void Submit(ScreenFrame frame)
    {
        Volatile.Write(ref _pending, frame);
        if (Interlocked.Exchange(ref _decoding, 1) == 1) return;
        _ = Task.Run(() =>
        {
            while (Interlocked.Exchange(ref _pending, null) is { } next)
            {
                var image = new BitmapImage();
                image.BeginInit();
                image.CacheOption = BitmapCacheOption.OnLoad;
                image.StreamSource = new MemoryStream(next.Jpeg);
                image.EndInit();
                image.Freeze();
                Dispatcher.Invoke(() => Show(image, next));
            }
            Volatile.Write(ref _decoding, 0);
            if (Volatile.Read(ref _pending) != null) Submit(Volatile.Read(ref _pending)!);
        });
    }

    private void Show(BitmapImage image, ScreenFrame frame)
    {
        Frame.Source = image;
        Status.Visibility = Visibility.Collapsed;
        // Licznik: klatki z ostatniej sekundy i rozmiar obrazu.
        var now = DateTime.UtcNow;
        _frames.Enqueue(now);
        while (_frames.Count > 0 && now - _frames.Peek() > TimeSpan.FromSeconds(1)) _frames.Dequeue();
        Meter.Text = $"{_frames.Count} kl./s · {frame.Width}×{frame.Height}";
    }

    private void Send(InputEvent e) => _ = _screen.SendAsync(e);

    private void OnSettingsChanged(object sender, System.Windows.Controls.SelectionChangedEventArgs e)
    {
        if (!_ready || ResolutionBox.SelectedIndex < 0 || FpsBox.SelectedIndex < 0 || QualityBox.SelectedIndex < 0) return;
        var settings = new ScreenSettings(Widths[ResolutionBox.SelectedIndex].Width, Rates[FpsBox.SelectedIndex], Qualities[QualityBox.SelectedIndex].Quality);
        _model.SaveScreenSettings(settings);
        _ = _screen.ConfigureAsync(settings);
        Frame.Focus();
    }

    private InputEvent Position(MouseEventArgs e)
    {
        var p = e.GetPosition(Frame);
        return InputEvent.Move(Math.Clamp(p.X / Math.Max(Frame.ActualWidth, 1), 0, 1), Math.Clamp(p.Y / Math.Max(Frame.ActualHeight, 1), 0, 1));
    }

    private static int Button(MouseButton button) => button switch { MouseButton.Right => 1, MouseButton.Middle => 2, _ => 0 };

    private void Key(KeyEventArgs e, bool down)
    {
        var key = e.Key == System.Windows.Input.Key.System ? e.SystemKey : e.Key;
        var vk = (ushort)KeyInterop.VirtualKeyFromKey(key);
        var extended = ExtendedKey?.GetValue(e) is true;
        // WPF zgłasza ogólne VK modyfikatorów — strona z Key (LeftShift/RightShift…).
        var code = key switch
        {
            System.Windows.Input.Key.LeftShift => "ShiftLeft", System.Windows.Input.Key.RightShift => "ShiftRight",
            System.Windows.Input.Key.LeftCtrl => "ControlLeft", System.Windows.Input.Key.RightCtrl => "ControlRight",
            System.Windows.Input.Key.LeftAlt => "AltLeft", System.Windows.Input.Key.RightAlt => "AltRight",
            System.Windows.Input.Key.LWin => "MetaLeft", System.Windows.Input.Key.RWin => "MetaRight",
            _ => KeyMap.CodeForWindows(vk, extended),
        };
        if (code != null) Send(InputEvent.Key(code, down));
    }
}
