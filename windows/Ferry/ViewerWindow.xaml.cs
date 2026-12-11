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
    // Wciśnięte klawisze i przyciski — puszczane, gdy okno traci fokus (Alt+Tab, klawisz Windows): puszczenie trafiłoby
    // do innego okna, a druga strona trzymałaby np. Alt (⌥) i każde kliknięcie byłoby ⌥-kliknięciem.
    private readonly HashSet<string> _heldKeys = [];
    private readonly HashSet<int> _heldButtons = [];
    // AltGr (ą, ę, ś…) Windows zgłasza jako lewy Ctrl + prawy Alt z tym samym czasem. Na Macu (Polski Pro) te znaki
    // to sam ⌥ + litera, a Ctrl (po zamianie ⌘) robił z nich skrót. Do Maca: lewy Ctrl czeka, aż wiadomo, czy to AltGr.
    private readonly bool _toMac;
    private int? _pendingCtrl;
    private bool _altGr;

    public ViewerWindow(RemoteScreen screen, string name, AppModel model, ScreenSettings settings, bool toMac = false)
    {
        _toMac = toMac;
        InitializeComponent();
        WindowTheme.Apply(this);
        _screen = screen;
        _model = model;
        foreach (var (n, _) in Widths) ResolutionBox.Items.Add(n);
        foreach (var r in Rates) FpsBox.Items.Add($"{r} kl./s");
        foreach (var (n, _) in Qualities) QualityBox.Items.Add(n);
        // Kilka ekranów po drugiej stronie — wybór monitora (PROTOCOL 7.3).
        foreach (var d in screen.Displays) DisplayBox.Items.Add($"{d.Name} · {d.Width}×{d.Height}");
        DisplayBox.Visibility = screen.Displays.Count > 1 && screen.CanConfigure ? Visibility.Visible : Visibility.Collapsed;
        DisplayBox.SelectedIndex = Math.Max(0, screen.Displays.ToList().FindIndex(d => d.Id == screen.Display));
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
        Closed += (_, _) =>
        {
            screen.Dispose();
            _h264?.Dispose();
        };
        _ = ReceiveAsync();
        if (!screen.Control) return;
        Frame.MouseMove += (_, e) => Send(Position(e));
        Frame.MouseDown += (_, e) =>
        {
            Frame.Focus();
            Frame.CaptureMouse();
            Send(Position(e));
            _heldButtons.Add(Button(e.ChangedButton));
            Send(InputEvent.Press(Button(e.ChangedButton), true));
        };
        Frame.MouseUp += (_, e) =>
        {
            _heldButtons.Remove(Button(e.ChangedButton));
            Send(InputEvent.Press(Button(e.ChangedButton), false));
            Frame.ReleaseMouseCapture();
        };
        Deactivated += (_, _) => ReleaseHeld();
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

    private readonly Queue<ScreenFrame> _pending = new();
    private int _decoding;
    private MfH264Decoder? _h264;
    private bool _waitingForKey;
    private WriteableBitmap? _bitmap;

    /// <summary>Dekodowanie w tle. JPEG: przy zaległościach tylko najnowsza klatka. H.264: każda po kolei (klatki P zależą od
    /// poprzednich), pokazywana ostatnia zdekodowana; po błędzie — prośba o klatkę kluczową.</summary>
    private void Submit(ScreenFrame frame)
    {
        lock (_pending)
        {
            if (frame.Codec == ScreenCodec.Jpeg) _pending.Clear();
            _pending.Enqueue(frame);
        }
        if (Interlocked.Exchange(ref _decoding, 1) == 1) return;
        _ = Task.Run(Drain);
    }

    private void Drain()
    {
        while (true)
        {
            ScreenFrame[] batch;
            lock (_pending)
            {
                if (_pending.Count == 0)
                {
                    Volatile.Write(ref _decoding, 0);
                    return;
                }
                batch = _pending.ToArray();
                _pending.Clear();
            }
            BitmapSource? jpeg = null;
            (int W, int H, byte[] Bgra)? raw = null;
            ScreenFrame? shownFrame = null;
            foreach (var frame in batch)
            {
                try
                {
                    if (frame.Codec == ScreenCodec.H264)
                    {
                        if (_waitingForKey && !frame.IsKey) continue;
                        _h264 ??= new MfH264Decoder();
                        var decoded = _h264.Decode(frame.Jpeg, frame.Width, frame.Height);
                        if (decoded == null) continue; // dekoder bywa o klatkę „do tyłu” — następna to nadrobi
                        _waitingForKey = false;
                        raw = decoded;
                        shownFrame = frame;
                    }
                    else
                    {
                        var image = new BitmapImage();
                        image.BeginInit();
                        image.CacheOption = BitmapCacheOption.OnLoad;
                        image.StreamSource = new MemoryStream(frame.Jpeg);
                        image.EndInit();
                        image.Freeze();
                        jpeg = image;
                        shownFrame = frame;
                    }
                }
                catch (Exception)
                {
                    // Dekoder się zgubił — od nowa od klatki kluczowej.
                    _h264?.Dispose();
                    _h264 = null;
                    _waitingForKey = true;
                    _ = _screen.RequestKeyframeAsync();
                }
            }
            if (shownFrame == null) continue;
            var shown = shownFrame;
            if (raw is { } r) Present(() => ShowRaw(r.W, r.H, r.Bgra, shown));
            else if (jpeg != null) Present(() => Show(jpeg, shown));
        }
    }

    private Action? _present;

    /// <summary>Do wątku okna bez czekania: dekodowanie leci dalej, a okno rysuje zawsze najnowszą gotową klatkę
    /// (pośrednie, których nie zdążyło narysować, przepadają — dekoder H.264 i tak je przetworzył).</summary>
    private void Present(Action show)
    {
        if (Interlocked.Exchange(ref _present, show) != null) return; // rysowanie już zaplanowane — weźmie najnowszą
        Dispatcher.BeginInvoke(() => Interlocked.Exchange(ref _present, null)?.Invoke());
    }

    /// <summary>Klatka H.264 (BGRA) do jednego bufora WriteableBitmap — bez nowych obiektów co klatkę.</summary>
    private void ShowRaw(int width, int height, byte[] bgra, ScreenFrame frame)
    {
        if (_bitmap == null || _bitmap.PixelWidth != width || _bitmap.PixelHeight != height)
        {
            _bitmap = new WriteableBitmap(width, height, 96, 96, System.Windows.Media.PixelFormats.Bgra32, null);
            Frame.Source = _bitmap;
        }
        _bitmap.WritePixels(new Int32Rect(0, 0, width, height), bgra, width * 4, 0);
        Status.Visibility = Visibility.Collapsed;
        Count(frame);
    }

    private void Show(BitmapSource image, ScreenFrame frame)
    {
        Frame.Source = image;
        _bitmap = null;
        Status.Visibility = Visibility.Collapsed;
        Count(frame);
    }

    private void Count(ScreenFrame frame)
    {
        // Licznik: klatki z ostatniej sekundy, rozmiar i kodek.
        var now = DateTime.UtcNow;
        _frames.Enqueue(now);
        while (_frames.Count > 0 && now - _frames.Peek() > TimeSpan.FromSeconds(1)) _frames.Dequeue();
        Meter.Text = $"{_frames.Count} kl./s · {frame.Width}×{frame.Height} · {(frame.Codec == ScreenCodec.H264 ? "H.264" : "JPEG")}";
    }

    private void Send(InputEvent e)
    {
        FlushPendingCtrl();
        _ = _screen.SendAsync(e);
    }

    /// Wstrzymany lewy Ctrl okazał się zwykłym Ctrl (za nim nie przyszedł prawy Alt) — wysyłamy go przed kolejnym zdarzeniem.
    private void FlushPendingCtrl()
    {
        if (_pendingCtrl == null) return;
        _pendingCtrl = null;
        _heldKeys.Add("ControlLeft");
        _ = _screen.SendAsync(InputEvent.Key("ControlLeft", true));
    }

    private void OnSettingsChanged(object sender, System.Windows.Controls.SelectionChangedEventArgs e)
    {
        if (!_ready || ResolutionBox.SelectedIndex < 0 || FpsBox.SelectedIndex < 0 || QualityBox.SelectedIndex < 0) return;
        var display = DisplayBox.SelectedIndex >= 0 && DisplayBox.SelectedIndex < _screen.Displays.Count ? _screen.Displays[DisplayBox.SelectedIndex].Id : 0;
        var settings = new ScreenSettings(Widths[ResolutionBox.SelectedIndex].Width, Rates[FpsBox.SelectedIndex], Qualities[QualityBox.SelectedIndex].Quality, display);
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
        if (code == null) return;
        if (_toMac && code == "ControlLeft")
        {
            // Sztuczny Ctrl z AltGr (także jego powtórzenia i puszczenie) nie trafia do Maca.
            if (_altGr) { if (!down) _altGr = false; return; }
            if (down && !_heldKeys.Contains(code))
            {
                _pendingCtrl ??= e.Timestamp;
                return;
            }
        }
        if (_toMac && code == "AltRight" && down && _pendingCtrl is { } at && at == e.Timestamp)
        {
            _pendingCtrl = null;
            _altGr = true;
        }
        if (down) _heldKeys.Add(code); else _heldKeys.Remove(code);
        Send(InputEvent.Key(code, down));
    }

    private void ReleaseHeld()
    {
        _pendingCtrl = null;
        _altGr = false;
        foreach (var button in _heldButtons) Send(InputEvent.Press(button, false));
        foreach (var code in _heldKeys) Send(InputEvent.Key(code, false));
        _heldButtons.Clear();
        _heldKeys.Clear();
    }
}
