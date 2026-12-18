using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading.Channels;
using Ferry.Core;
using Drawing = System.Drawing;
using Forms = System.Windows.Forms;

namespace Ferry;

/// <summary>Funkcje Win32 do ekranu, myszy i klawiatury.</summary>
internal static class Win32
{
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }

    [StructLayout(LayoutKind.Sequential)]
    public struct MOUSEINPUT { public int dx, dy; public int mouseData; public uint dwFlags, time; public IntPtr dwExtraInfo; }

    [StructLayout(LayoutKind.Sequential)]
    public struct KEYBDINPUT { public ushort wVk, wScan; public uint dwFlags, time; public IntPtr dwExtraInfo; }

    [StructLayout(LayoutKind.Explicit)]
    public struct INPUTUNION { [FieldOffset(0)] public MOUSEINPUT mi; [FieldOffset(0)] public KEYBDINPUT ki; }

    [StructLayout(LayoutKind.Sequential)] public struct INPUT { public uint type; public INPUTUNION u; }

    [StructLayout(LayoutKind.Sequential)]
    public struct CURSORINFO { public int cbSize, flags; public IntPtr hCursor; public POINT ptScreenPos; }

    [StructLayout(LayoutKind.Sequential)]
    public struct MSLLHOOKSTRUCT { public POINT pt; public uint mouseData, flags, time; public IntPtr dwExtraInfo; }

    [StructLayout(LayoutKind.Sequential)]
    public struct KBDLLHOOKSTRUCT { public uint vkCode, scanCode, flags, time; public IntPtr dwExtraInfo; }

    public delegate IntPtr HookProc(int code, IntPtr wParam, IntPtr lParam);

    public const uint INPUT_MOUSE = 0, INPUT_KEYBOARD = 1;
    public const uint MOUSEEVENTF_MOVE = 0x0001, MOUSEEVENTF_LEFTDOWN = 0x0002, MOUSEEVENTF_LEFTUP = 0x0004, MOUSEEVENTF_RIGHTDOWN = 0x0008,
        MOUSEEVENTF_RIGHTUP = 0x0010, MOUSEEVENTF_MIDDLEDOWN = 0x0020, MOUSEEVENTF_MIDDLEUP = 0x0040, MOUSEEVENTF_WHEEL = 0x0800,
        MOUSEEVENTF_HWHEEL = 0x1000, MOUSEEVENTF_VIRTUALDESK = 0x4000, MOUSEEVENTF_ABSOLUTE = 0x8000,
        MOUSEEVENTF_XDOWN = 0x0080, MOUSEEVENTF_XUP = 0x0100;
    /// <summary>Boczne przyciski: XBUTTON1 = „wstecz” (w protokole 3), XBUTTON2 = „dalej” (4).</summary>
    public const int XBUTTON1 = 1, XBUTTON2 = 2;
    public const uint KEYEVENTF_EXTENDEDKEY = 0x0001, KEYEVENTF_KEYUP = 0x0002;
    public const int WH_KEYBOARD_LL = 13, WH_MOUSE_LL = 14;
    public const int WM_MOUSEMOVE = 0x0200, WM_LBUTTONDOWN = 0x0201, WM_LBUTTONUP = 0x0202, WM_RBUTTONDOWN = 0x0204, WM_RBUTTONUP = 0x0205,
        WM_MBUTTONDOWN = 0x0207, WM_MBUTTONUP = 0x0208, WM_MOUSEWHEEL = 0x020A, WM_MOUSEHWHEEL = 0x020E,
        WM_XBUTTONDOWN = 0x020B, WM_XBUTTONUP = 0x020C,
        WM_KEYDOWN = 0x0100, WM_KEYUP = 0x0101, WM_SYSKEYDOWN = 0x0104, WM_SYSKEYUP = 0x0105;
    public const uint LLKHF_EXTENDED = 0x01, LLKHF_INJECTED = 0x10, LLMHF_INJECTED = 0x01;
    public const int CURSOR_SHOWING = 0x0001, DI_NORMAL = 0x0003;

    [DllImport("user32.dll", SetLastError = true)] public static extern uint SendInput(uint count, INPUT[] inputs, int size);
    [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT point);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern uint MapVirtualKey(uint code, uint mapType);
    [DllImport("user32.dll")] public static extern bool GetCursorInfo(ref CURSORINFO info);
    [DllImport("user32.dll")] public static extern bool DrawIconEx(IntPtr hdc, int x, int y, IntPtr icon, int w, int h, int step, IntPtr brush, int flags);
    [DllImport("user32.dll", SetLastError = true)] public static extern IntPtr SetWindowsHookEx(int id, HookProc proc, IntPtr module, uint thread);
    [DllImport("user32.dll")] public static extern bool UnhookWindowsHookEx(IntPtr hook);
    [DllImport("user32.dll")] public static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr wParam, IntPtr lParam);
    [DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string? name);

    public static void Send(params INPUT[] inputs) => SendInput((uint)inputs.Length, inputs, Marshal.SizeOf<INPUT>());

    public static INPUT Mouse(uint flags, int dx = 0, int dy = 0, int data = 0) =>
        new() { type = INPUT_MOUSE, u = new INPUTUNION { mi = new MOUSEINPUT { dx = dx, dy = dy, mouseData = data, dwFlags = flags } } };

    public static INPUT Key(ushort vk, bool down, bool extended) => new()
    {
        type = INPUT_KEYBOARD,
        u = new INPUTUNION
        {
            ki = new KEYBDINPUT
            {
                wVk = vk, wScan = (ushort)MapVirtualKey(vk, 0),
                dwFlags = (down ? 0 : KEYEVENTF_KEYUP) | (extended ? KEYEVENTF_EXTENDEDKEY : 0),
            },
        },
    };

    /// <summary>Cały pulpit (wszystkie monitory), w pikselach.</summary>
    public static Drawing.Rectangle Desktop => Forms.SystemInformation.VirtualScreen;
}

/// <summary>Klatki głównego ekranu: kopia GDI od razu w docelowym rozmiarze (StretchBlt z wygładzaniem) + kursor.</summary>
public sealed class ScreenCapturer : IScreenSource
{
    private static readonly ImageCodecInfo Jpeg = ImageCodecInfo.GetImageEncoders().First(c => c.FormatID == ImageFormat.Jpeg.Guid);
    private const int SRCCOPY = 0x00CC0020, HALFTONE = 4;

    [DllImport("user32.dll")] private static extern IntPtr GetDC(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern int ReleaseDC(IntPtr hwnd, IntPtr hdc);
    [DllImport("gdi32.dll")] private static extern bool StretchBlt(IntPtr dest, int x, int y, int w, int h, IntPtr src, int sx, int sy, int sw, int sh, int rop);
    [DllImport("gdi32.dll")] private static extern int SetStretchBltMode(IntPtr hdc, int mode);
    [DllImport("gdi32.dll")] private static extern bool SetBrushOrgEx(IntPtr hdc, int x, int y, IntPtr previous);

    private Drawing.Bitmap? _bitmap; // ten sam bufor dla kolejnych klatek
    private Drawing.Rectangle _duplicationBounds;

    /// <summary>Ekrany: główny ma id 0, pozostałe po kolei od lewej (PROTOCOL 7.3).</summary>
    internal static List<Forms.Screen> OrderedScreens() =>
        Forms.Screen.AllScreens.OrderByDescending(s => s.Primary).ThenBy(s => s.Bounds.X).ThenBy(s => s.Bounds.Y).ToList();

    public IReadOnlyList<DisplayInfo> Displays =>
        OrderedScreens().Select((s, i) => new DisplayInfo(i, s.Primary ? "Główny" : $"Ekran {i + 1}", s.Bounds.Width, s.Bounds.Height, s.Primary)
        {
            Frame = new Box(s.Bounds.X, s.Bounds.Y, s.Bounds.Width, s.Bounds.Height),
        }).ToList();

    /// <summary>Obszar ekranu z ostatniej klatki — do przeliczania współrzędnych myszy z podglądu.</summary>
    public Drawing.Rectangle CurrentBounds { get; private set; } = Forms.Screen.PrimaryScreen!.Bounds;

    private static Drawing.Rectangle BoundsFor(int display)
    {
        var screens = OrderedScreens();
        return (display >= 0 && display < screens.Count ? screens[display] : screens[0]).Bounds;
    }
    private DesktopDuplication? _duplication;
    private DateTime _duplicationRetryAt;

    /// <summary>Sposób kopiowania ekranu (do ustawień): Desktop Duplication albo GDI z powodem.</summary>
    public static string Method { get; private set; } = "jeszcze nieużywana";
    private byte[]? _previous;
    private ScreenFrame? _lastFrame;
    private readonly object _lock = new();

    private readonly MfH264Encoder _h264 = new();
    private readonly object _encodeLock = new();
    private bool _keyRequested;
    private long _grabStamp, _encodedStamp, _order;
    public bool SupportsH264 => WindowsH264.Available;

    public void RequestKeyframe()
    {
        lock (_lock)
        {
            _keyRequested = true;
            _h264.RequestKeyframe();
        }
    }

    public Task<ScreenFrame> CaptureAsync(ScreenSettings settings, ScreenCodec codec = ScreenCodec.Jpeg) => Task.Run(() =>
    {
        if (codec == ScreenCodec.H264) return CaptureH264(settings);
        byte[] pixels;
        int width, height, stride;
        // Etap 1 (pod blokadą, krótki): kopia ekranu w docelowym rozmiarze do tablicy pikseli.
        lock (_lock)
        {
            pixels = Grab(settings, out width, out height, out stride, out bool same);
            // Obraz się nie zmienił — bez kodowania i bez wysyłania.
            if (same && _lastFrame != null) return _lastFrame with { IsRepeat = true };
        }
        return EncodeJpeg(pixels, width, height, stride, settings);
    });

    /// <summary>H.264 w trzech etapach: kopia ekranu (pod blokadą przechwytywania), konwersja do NV12 (bez blokady, równolegle
    /// z następną kopią), kodowanie (po kolei pod blokadą kodera; klatka starsza od już zakodowanej jest pomijana).
    /// Zakodowane klatki dostają kolejny numer Order — wysyłka idzie w tej kolejności.</summary>
    private ScreenFrame CaptureH264(ScreenSettings settings)
    {
        byte[] pixels;
        int width, height, stride;
        long mine;
        lock (_lock)
        {
            mine = ++_grabStamp;
            pixels = Grab(settings, out width, out height, out stride, out bool same, even: true);
            if (same && !_keyRequested) return Skipped(width, height);
            _keyRequested = false;
        }
        var nv12 = new byte[width * height * 3 / 2];
        ColorConvert.Bgr24ToNv12(pixels, width, height, stride, nv12);
        lock (_encodeLock)
        {
            if (mine < _encodedStamp) return Skipped(width, height); // drugi wątek zakodował już nowszy obraz
            _encodedStamp = mine;
            var bitrate = H264Rates.BitsPerSecond(width, height, settings.Quality, settings.Fps);
            if (_h264.Encode(nv12, width, height, settings.Fps, bitrate) is not { } frame) return Skipped(width, height);
            return new ScreenFrame(frame.Data, width, height, Codec: ScreenCodec.H264, IsKey: frame.IsKey, Order: ++_order);
        }
    }

    private static ScreenFrame Skipped(int width, int height) => new([], width, height, IsRepeat: true, Codec: ScreenCodec.H264, IsKey: false);

    /// <summary>Kopia ekranu w docelowym rozmiarze (StretchBlt) do tablicy BGR24; same = identyczna z poprzednią.</summary>
    private byte[] Grab(ScreenSettings settings, out int width, out int height, out int stride, out bool same, bool even = false)
    {
        var bounds = BoundsFor(settings.Display);
        CurrentBounds = bounds;
        if (_duplication != null && _duplicationBounds != bounds)
        {
            // Inny monitor — nowa kopia przez Desktop Duplication na właściwym wyjściu.
            _duplication.Dispose();
            _duplication = null;
            _previous = null;
        }
        if (DateTime.UtcNow >= _duplicationRetryAt)
        {
            try
            {
                if (_duplication == null)
                {
                    _duplication = new DesktopDuplication(bounds.X, bounds.Y);
                    _duplicationBounds = bounds;
                    Method = "Desktop Duplication (karta graficzna)";
                    WindowsH264.Log($"Kopia ekranu: {Method}, {_duplication.SourceWidth}×{_duplication.SourceHeight}");
                }
                var d = _duplication;
                width = Math.Min(settings.MaxWidth, d.SourceWidth);
                height = (int)Math.Round(d.SourceHeight * (double)width / d.SourceWidth);
                if (even) { width &= ~1; height &= ~1; }
                // Czekamy na nową klatkę najwyżej pół okresu — przy nieruchomym ekranie wraca „bez zmian”.
                var pixels = d.Grab(width, height, Math.Clamp(500 / Math.Max(settings.Fps, 1), 1, 50), out stride, out same);
                if (!same) DrawCursor(pixels, width, height, stride, (double)width / d.SourceWidth, d.Left, d.Top);
                _previous = null;
                return pixels;
            }
            catch (Exception e)
            {
                _duplication?.Dispose();
                _duplication = null;
                _duplicationRetryAt = DateTime.UtcNow.AddSeconds(5);
                var method = $"GDI (Desktop Duplication: {e.Message})";
                if (method != Method) WindowsH264.Log($"Kopia ekranu: {method}");
                Method = method;
            }
        }
        {
            width = Math.Min(settings.MaxWidth, bounds.Width);
            height = (int)Math.Round(bounds.Height * (double)width / bounds.Width);
            if (even) { width &= ~1; height &= ~1; } // H.264 / NV12 wymagają parzystych wymiarów
            if (_bitmap == null || _bitmap.Width != width || _bitmap.Height != height)
            {
                _bitmap?.Dispose();
                _bitmap = new Drawing.Bitmap(width, height, PixelFormat.Format24bppRgb);
                _previous = null;
            }
            using (var g = Drawing.Graphics.FromImage(_bitmap))
            {
                var dest = g.GetHdc();
                var screen = GetDC(IntPtr.Zero);
                try
                {
                    SetStretchBltMode(dest, HALFTONE);
                    SetBrushOrgEx(dest, 0, 0, IntPtr.Zero);
                    // Bez CAPTUREBLT — ta flaga mocno spowalnia kopię (DWM i tak składa okna półprzezroczyste).
                    StretchBlt(dest, 0, 0, width, height, screen, bounds.X, bounds.Y, bounds.Width, bounds.Height, SRCCOPY);
                    var cursor = new Win32.CURSORINFO { cbSize = Marshal.SizeOf<Win32.CURSORINFO>() };
                    if (Win32.GetCursorInfo(ref cursor) && (cursor.flags & Win32.CURSOR_SHOWING) != 0)
                    {
                        double scale = (double)width / bounds.Width;
                        int size = Math.Max(12, (int)(32 * Math.Max(scale, 0.5)));
                        Win32.DrawIconEx(dest, (int)((cursor.ptScreenPos.X - bounds.X) * scale), (int)((cursor.ptScreenPos.Y - bounds.Y) * scale),
                            cursor.hCursor, size, size, 0, IntPtr.Zero, Win32.DI_NORMAL);
                    }
                }
                finally
                {
                    ReleaseDC(IntPtr.Zero, screen);
                    g.ReleaseHdc(dest);
                }
            }
            var data = _bitmap.LockBits(new Drawing.Rectangle(0, 0, width, height), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
            stride = data.Stride;
            var pixels = new byte[stride * height];
            Marshal.Copy(data.Scan0, pixels, 0, pixels.Length);
            _bitmap.UnlockBits(data);
            same = _previous != null && _previous.AsSpan().SequenceEqual(pixels);
            _previous = pixels;
            return pixels;
        }
    }

    /// <summary>Kursor na obrazie z Desktop Duplication (tam go nie ma): rysowany na małym wycinku przez GDI i wklejany z powrotem.</summary>
    private static void DrawCursor(byte[] pixels, int width, int height, int stride, double scale, int left, int top)
    {
        var cursor = new Win32.CURSORINFO { cbSize = Marshal.SizeOf<Win32.CURSORINFO>() };
        if (!Win32.GetCursorInfo(ref cursor) || (cursor.flags & Win32.CURSOR_SHOWING) == 0) return;
        int size = Math.Max(12, (int)(32 * Math.Max(scale, 0.5)));
        int x = (int)((cursor.ptScreenPos.X - left) * scale), y = (int)((cursor.ptScreenPos.Y - top) * scale);
        int x0 = Math.Max(0, x), y0 = Math.Max(0, y), x1 = Math.Min(width, x + size), y1 = Math.Min(height, y + size);
        if (x1 <= x0 || y1 <= y0) return;
        int pw = x1 - x0, ph = y1 - y0;
        using var patch = new Drawing.Bitmap(pw, ph, PixelFormat.Format24bppRgb);
        var rect = new Drawing.Rectangle(0, 0, pw, ph);
        var data = patch.LockBits(rect, ImageLockMode.WriteOnly, PixelFormat.Format24bppRgb);
        for (int r = 0; r < ph; r++) Marshal.Copy(pixels, (y0 + r) * stride + x0 * 3, data.Scan0 + r * data.Stride, pw * 3);
        patch.UnlockBits(data);
        using (var g = Drawing.Graphics.FromImage(patch))
        {
            var hdc = g.GetHdc();
            try { Win32.DrawIconEx(hdc, x - x0, y - y0, cursor.hCursor, size, size, 0, IntPtr.Zero, Win32.DI_NORMAL); }
            finally { g.ReleaseHdc(hdc); }
        }
        data = patch.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
        for (int r = 0; r < ph; r++) Marshal.Copy(data.Scan0 + r * data.Stride, pixels, (y0 + r) * stride + x0 * 3, pw * 3);
        patch.UnlockBits(data);
    }

    /// <summary>Kodowanie JPEG (bez blokady — może się nakładać z kopią następnej klatki).</summary>
    private ScreenFrame EncodeJpeg(byte[] pixels, int width, int height, int stride, ScreenSettings settings)
    {
        var handle = GCHandle.Alloc(pixels, GCHandleType.Pinned);
        try
        {
            using var image = new Drawing.Bitmap(width, height, stride, PixelFormat.Format24bppRgb, handle.AddrOfPinnedObject());
            foreach (var quality in new[] { settings.Quality, settings.Quality * 0.7, 0.3 })
            {
                using var output = new MemoryStream();
                using var parameters = new EncoderParameters(1);
                parameters.Param[0] = new EncoderParameter(Encoder.Quality, (long)Math.Round(quality * 100));
                image.Save(output, Jpeg, parameters);
                if (output.Length < 1_000_000)
                {
                    var frame = new ScreenFrame(output.ToArray(), width, height);
                    lock (_lock) _lastFrame = frame;
                    return frame;
                }
            }
        }
        finally
        {
            handle.Free();
        }
        throw new FerryException(FerryError.Remote, "too-big");
    }
}

/// <summary>Wykonuje zdarzenia z drugiego komputera przez SendInput.</summary>
public sealed class InputInjector(Func<bool> swapCommandControl, Func<Drawing.Rectangle>? viewedScreen = null) : IInputSink
{
    private readonly object _lock = new();
    private readonly HashSet<int> _buttons = [];
    private readonly HashSet<string> _keys = [];
    private (ScreenEdge Edge, Action<double> OnLeave)? _shared;
    // Wspólna mysz z numerem ekranu (od 1.8.7): ekran wjazdu (tylko przez jego krawędź kursor wraca) i wszystkie monitory.
    private Box? _sharedEntry;
    private List<Box> _sharedDisplays = [];

    // Przeciąganie plików przez krawędź (PROTOCOL 7.5).
    private string? _dragBatch;
    private bool _dragHeld, _dragPressed;

    /// <summary>Kursor wjechał z plikami — czekamy na nie z „wirtualnie” wciśniętym przyciskiem.</summary>
    public void Drag(string batch, IReadOnlyList<string> names)
    {
        lock (_lock)
        {
            _dragBatch = batch;
            _dragHeld = true;
            _dragPressed = false;
        }
    }

    /// <summary>Pliki dotarły: jeśli przycisk po drugiej stronie wciąż wciśnięty — wciskamy go tu (do systemowego przeciągania) i true.</summary>
    public bool ClaimDrag(string batch)
    {
        lock (_lock)
        {
            if (_dragBatch != batch || !_dragHeld || _shared == null) return false;
            _dragPressed = true;
            _buttons.Add(0);
            Win32.Send(Win32.Mouse(Win32.MOUSEEVENTF_LEFTDOWN));
            return true;
        }
    }

    public void Apply(InputEvent e, PairedPeer from)
    {
        lock (_lock)
        {
            switch (e.Kind)
            {
                case InputKind.Move:
                    // Współrzędne względem ekranu pokazywanego w podglądzie (PROTOCOL 7.3).
                    var screen = viewedScreen?.Invoke() ?? Forms.Screen.PrimaryScreen!.Bounds;
                    MoveTo((int)(screen.X + e.X * (screen.Width - 1)), (int)(screen.Y + e.Y * (screen.Height - 1)));
                    break;
                case InputKind.Relative:
                    Relative(e.X, e.Y);
                    break;
                case InputKind.Button:
                    // Przeciąganie z drugiego komputera, zanim pliki dotarły: przycisk nie był tu wciśnięty — tylko zapamiętujemy puszczenie.
                    if (e.Button == 0 && !e.Down && _dragBatch != null && !_dragPressed)
                    {
                        _dragHeld = false;
                        return;
                    }
                    if (e.Button == 0 && !e.Down) { _dragBatch = null; _dragPressed = false; }
                    if (e.Down) _buttons.Add(e.Button); else _buttons.Remove(e.Button);
                    Win32.Send(ButtonInput(e.Button, e.Down));
                    break;
                case InputKind.Scroll:
                    if (e.Y != 0) Win32.Send(Win32.Mouse(Win32.MOUSEEVENTF_WHEEL, data: (int)Math.Round(-e.Y * 120)));
                    if (e.X != 0) Win32.Send(Win32.Mouse(Win32.MOUSEEVENTF_HWHEEL, data: (int)Math.Round(e.X * 120)));
                    break;
                case InputKind.Key:
                    var code = from.Platform == "mac" && swapCommandControl() ? KeyMap.Swapped(e.Code) : e.Code;
                    if (!KeyMap.WindowsByCode.TryGetValue(code, out var vk)) return;
                    if (e.Down) _keys.Add(code); else _keys.Remove(code);
                    Win32.Send(Win32.Key(vk, e.Down, KeyMap.IsExtended(code)));
                    break;
            }
        }
    }

    /// <summary>0 lewy, 1 prawy, 2 środkowy, 3 boczny „wstecz”, 4 boczny „dalej”.</summary>
    private static Win32.INPUT ButtonInput(int button, bool down) => button switch
    {
        1 => Win32.Mouse(down ? Win32.MOUSEEVENTF_RIGHTDOWN : Win32.MOUSEEVENTF_RIGHTUP),
        2 => Win32.Mouse(down ? Win32.MOUSEEVENTF_MIDDLEDOWN : Win32.MOUSEEVENTF_MIDDLEUP),
        3 => Win32.Mouse(down ? Win32.MOUSEEVENTF_XDOWN : Win32.MOUSEEVENTF_XUP, data: Win32.XBUTTON1),
        4 => Win32.Mouse(down ? Win32.MOUSEEVENTF_XDOWN : Win32.MOUSEEVENTF_XUP, data: Win32.XBUTTON2),
        _ => Win32.Mouse(down ? Win32.MOUSEEVENTF_LEFTDOWN : Win32.MOUSEEVENTF_LEFTUP),
    };

    private static void MoveTo(int x, int y)
    {
        var desktop = Win32.Desktop;
        int nx = (int)((x - desktop.X) * 65535.0 / Math.Max(desktop.Width - 1, 1));
        int ny = (int)((y - desktop.Y) * 65535.0 / Math.Max(desktop.Height - 1, 1));
        Win32.Send(Win32.Mouse(Win32.MOUSEEVENTF_MOVE | Win32.MOUSEEVENTF_ABSOLUTE | Win32.MOUSEEVENTF_VIRTUALDESK, nx, ny));
    }

    private void Relative(double dx, double dy)
    {
        Win32.GetCursorPos(out var current);
        var desktop = Win32.Desktop;
        double x = current.X + dx, y = current.Y + dy;
        if (_shared is { } multi && _sharedEntry is { } entry)
        {
            // Kilka ekranów: powrót tylko przez krawędź ekranu wjazdu, ruch po wszystkich monitorach.
            if (SharedGeometry.Leave(multi.Edge, entry, _sharedDisplays, x, y) is { } back)
            {
                _shared = null;
                multi.OnLeave(back);
                return;
            }
            var (cx, cy) = SharedGeometry.Clamp(x, y, current.X, current.Y, _sharedDisplays);
            MoveTo(cx, cy);
            return;
        }
        if (_shared is { } shared)
        {
            double? left = shared.Edge switch
            {
                ScreenEdge.Left when x < desktop.Left => (y - desktop.Top) / desktop.Height,
                ScreenEdge.Right when x >= desktop.Right => (y - desktop.Top) / desktop.Height,
                ScreenEdge.Top when y < desktop.Top => (x - desktop.Left) / desktop.Width,
                ScreenEdge.Bottom when y >= desktop.Bottom => (x - desktop.Left) / desktop.Width,
                _ => null,
            };
            if (left is { } position)
            {
                _shared = null;
                shared.OnLeave(Math.Clamp(position, 0, 1));
                return;
            }
        }
        MoveTo((int)Math.Clamp(x, desktop.Left, desktop.Right - 1), (int)Math.Clamp(y, desktop.Top, desktop.Bottom - 1));
    }

    public void BeginShared(ScreenEdge edge, double position, int? display, PairedPeer from, Action<double> onLeave)
    {
        lock (_lock)
        {
            _shared = (edge, onLeave);
            var screens = ScreenCapturer.OrderedScreens();
            if (display is { } id && id >= 0 && id < screens.Count)
            {
                // Wjazd na wskazany monitor (PROTOCOL 6.5, 1.8.7).
                var b = screens[id].Bounds;
                var e = new Box(b.X, b.Y, b.Width, b.Height);
                _sharedEntry = e;
                _sharedDisplays = screens.Select(s => new Box(s.Bounds.X, s.Bounds.Y, s.Bounds.Width, s.Bounds.Height)).ToList();
                var q = Math.Clamp(position, 0, 1);
                var (ex, ey) = edge switch
                {
                    ScreenEdge.Left => (e.X + 2, e.Y + (int)(q * e.H)),
                    ScreenEdge.Right => (e.Right - 3, e.Y + (int)(q * e.H)),
                    ScreenEdge.Top => (e.X + (int)(q * e.W), e.Y + 2),
                    _ => (e.X + (int)(q * e.W), e.Bottom - 3),
                };
                Win32.SetCursorPos(ex, ey);
                return;
            }
            _sharedEntry = null;
            var d = Win32.Desktop;
            var p = Math.Clamp(position, 0, 1);
            var (x, y) = edge switch
            {
                ScreenEdge.Left => (d.Left + 2, d.Top + (int)(p * d.Height)),
                ScreenEdge.Right => (d.Right - 3, d.Top + (int)(p * d.Height)),
                ScreenEdge.Top => (d.Left + (int)(p * d.Width), d.Top + 2),
                _ => (d.Left + (int)(p * d.Width), d.Bottom - 3),
            };
            Win32.SetCursorPos(x, y);
        }
    }

    public void EndShared()
    {
        lock (_lock)
        {
            _shared = null;
            ReleaseAll();
        }
    }

    /// <summary>Koniec sesji sterowania: puszczamy to, co zostało wciśnięte (zerwane połączenie, zamknięty podgląd).</summary>
    public void ReleaseAll()
    {
        lock (_lock)
        {
            foreach (var b in _buttons.ToList()) Win32.Send(ButtonInput(b, false));
            foreach (var k in _keys.ToList()) if (KeyMap.WindowsByCode.TryGetValue(k, out var vk)) Win32.Send(Win32.Key(vk, false, KeyMap.IsExtended(k)));
            _buttons.Clear();
            _dragBatch = null;
            _dragPressed = false;
            _keys.Clear();
        }
    }
}

/// <summary>
/// Wspólna mysz po stronie sterującej (PROTOCOL 6.5): kursor wyjeżdża za ustawioną krawędź pulpitu i steruje drugim
/// komputerem. Niskopoziomowe haki myszy i klawiatury na osobnym wątku z pętlą komunikatów.
/// </summary>
public sealed class SharedMouseController : IDisposable
{
    public Func<(PairedPeer Peer, string Host, int Port, KvmLayout Layout)?> Target { get; set; } = () => null;
    public FerryNode? Node { get; set; }
    public event Action<string?>? Changed;
    public event Action<string>? Failed;

    private Thread? _thread;
    private uint _threadId;
    private IntPtr _mouseHook, _keyboardHook;
    private Win32.HookProc? _mouseProc, _keyboardProc; // trzymane, żeby GC ich nie zwolnił
    private volatile bool _active, _connecting, _parked;
    private Win32.POINT _anchor, _edgePoint;
    // Ruch zebrany, gdy kursor już zaparkowany, a sesja jeszcze się łączy — wysyłany na start (szybki ruch nie ginie).
    private readonly object _moveLock = new();
    private int _pendingDx, _pendingDy;
    // Większe skoki to „spóźnione” zdarzenia sprzed przeparkowania kursora (pt liczone od starej pozycji) — pomijane.
    private int _limitX = int.MaxValue, _limitY = int.MaxValue;
    private SharedInput? _session;
    private Channel<InputEvent>? _queue;
    private KvmLayout? _layout;
    private DateTime _cooldown = DateTime.MinValue;
    private bool _ctrl, _alt;
    private volatile bool _toMac; // drugi komputer to Mac: bez sztucznego Ctrl z AltGr (patrz KeyboardHook)

    [DllImport("user32.dll")] private static extern int GetMessage(out MSG msg, IntPtr hwnd, uint min, uint max);
    [DllImport("user32.dll")] private static extern bool PostThreadMessage(uint thread, uint msg, IntPtr w, IntPtr l);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [StructLayout(LayoutKind.Sequential)] private struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam, lParam; public uint time; public Win32.POINT pt; }

    public bool IsRunning => _thread != null;
    public bool IsActive => _active;

    public void Start()
    {
        if (_thread != null) return;
        _thread = new Thread(() =>
        {
            _threadId = GetCurrentThreadId();
            _mouseProc = MouseHook;
            _keyboardProc = KeyboardHook;
            var module = Win32.GetModuleHandle(null);
            _mouseHook = Win32.SetWindowsHookEx(Win32.WH_MOUSE_LL, _mouseProc, module, 0);
            _keyboardHook = Win32.SetWindowsHookEx(Win32.WH_KEYBOARD_LL, _keyboardProc, module, 0);
            while (GetMessage(out _, IntPtr.Zero, 0, 0) > 0) { }
            Win32.UnhookWindowsHookEx(_mouseHook);
            Win32.UnhookWindowsHookEx(_keyboardHook);
        }) { IsBackground = true, Name = "Ferry.SharedMouse" };
        _thread.Start();
    }

    public void Stop()
    {
        Release(null);
        if (_thread == null) return;
        PostThreadMessage(_threadId, 0x0012 /* WM_QUIT */, IntPtr.Zero, IntPtr.Zero);
        _thread = null;
    }

    private IntPtr MouseHook(int code, IntPtr wParam, IntPtr lParam)
    {
        if (code < 0) return Win32.CallNextHookEx(_mouseHook, code, wParam, lParam);
        var info = Marshal.PtrToStructure<Win32.MSLLHOOKSTRUCT>(lParam);
        if ((info.flags & Win32.LLMHF_INJECTED) != 0) return Win32.CallNextHookEx(_mouseHook, code, wParam, lParam);
        int message = (int)wParam;
        if (!_active)
        {
            if (_parked)
            {
                // Łączenie w toku: kursor już schowany na środku — ruch zbieramy, kliknięcia i kółko pomijamy.
                if (message == Win32.WM_MOUSEMOVE)
                {
                    int px = info.pt.X - _anchor.X, py = info.pt.Y - _anchor.Y;
                    if (Math.Abs(px) <= _limitX && Math.Abs(py) <= _limitY)
                        lock (_moveLock) { _pendingDx += px; _pendingDy += py; }
                }
                return 1;
            }
            // Ruch, który dotknął krawędzi, nie może dojść do systemu po zaparkowaniu kursora (cofnąłby go na krawędź).
            if (message == Win32.WM_MOUSEMOVE && CheckEdge(info.pt)) return 1;
            return Win32.CallNextHookEx(_mouseHook, code, wParam, lParam);
        }
        switch (message)
        {
            case Win32.WM_MOUSEMOVE:
                int dx = info.pt.X - _anchor.X, dy = info.pt.Y - _anchor.Y;
                if (Math.Abs(dx) > _limitX || Math.Abs(dy) > _limitY) break;
                if (dx != 0 || dy != 0) Enqueue(InputEvent.Rel(dx, dy));
                break;
            case Win32.WM_LBUTTONDOWN: Enqueue(InputEvent.Press(0, true)); break;
            case Win32.WM_LBUTTONUP:
                Enqueue(InputEvent.Press(0, false));
                EndLocalPress();
                break;
            case Win32.WM_RBUTTONDOWN: Enqueue(InputEvent.Press(1, true)); break;
            case Win32.WM_RBUTTONUP: Enqueue(InputEvent.Press(1, false)); break;
            case Win32.WM_MBUTTONDOWN: Enqueue(InputEvent.Press(2, true)); break;
            case Win32.WM_MBUTTONUP: Enqueue(InputEvent.Press(2, false)); break;
            case Win32.WM_MOUSEWHEEL: Enqueue(InputEvent.Scroll(0, -(short)(info.mouseData >> 16) / 120.0)); break;
            case Win32.WM_MOUSEHWHEEL: Enqueue(InputEvent.Scroll((short)(info.mouseData >> 16) / 120.0, 0)); break;
        }
        return 1; // przechwycone — ten komputer ich nie dostaje (kursor stoi w miejscu)
    }

    private IntPtr KeyboardHook(int code, IntPtr wParam, IntPtr lParam)
    {
        if (code < 0 || !_active) return Win32.CallNextHookEx(_keyboardHook, code, wParam, lParam);
        var info = Marshal.PtrToStructure<Win32.KBDLLHOOKSTRUCT>(lParam);
        if ((info.flags & Win32.LLKHF_INJECTED) != 0) return Win32.CallNextHookEx(_keyboardHook, code, wParam, lParam);
        int message = (int)wParam;
        bool down = message is Win32.WM_KEYDOWN or Win32.WM_SYSKEYDOWN;
        // AltGr (ą, ę, ś…) = sztuczny lewy Ctrl (scanCode 0x21D) + prawy Alt. Na Macu (Polski Pro) te znaki to sam ⌥,
        // a Ctrl (po zamianie ⌘) robił z nich skrót — sztucznego Ctrl do Maca nie wysyłamy.
        if (_toMac && info.vkCode == 0xA2 && (info.scanCode & 0x200) != 0) return 1;
        var keyCode = KeyMap.CodeForWindows((ushort)info.vkCode, (info.flags & Win32.LLKHF_EXTENDED) != 0);
        if (keyCode is "ControlLeft" or "ControlRight") _ctrl = down;
        if (keyCode is "AltLeft" or "AltRight") _alt = down;
        // Awaryjny powrót: Ctrl+Alt+Esc.
        if (down && keyCode == "Escape" && _ctrl && _alt)
        {
            Release(null);
            return 1;
        }
        if (keyCode != null) Enqueue(InputEvent.Key(keyCode, down));
        return 1;
    }

    /// <summary>Ten komputer jest teraz sterowany wspólną myszą drugiego — wtedy sam nie przejmuje kursora.</summary>
    public volatile bool Suspended;

    /// <summary>true = kursor zaparkowany (zdarzenie trzeba połknąć).</summary>
    private bool CheckEdge(Win32.POINT point)
    {
        if (Suspended || _connecting || DateTime.UtcNow < _cooldown || Node is not { } node || Target() is not { } target) return false;
        // Tylko przez wspólny odcinek krawędzi monitora i drugiego komputera (układ ekranów).
        if (target.Layout.Exit(point.X, point.Y) is not { } position) return false;
        _connecting = true;
        _layout = target.Layout;
        _toMac = target.Peer.Platform == "mac";
        _anchor = point;
        _edgePoint = point;
        // Lewy przycisk wciśnięty przy krawędzi = coś jest przeciągane (może pliki — PROTOCOL 7.5).
        bool held = (GetAsyncKeyState(0x01) & 0x8000) != 0;
        var bounds = Forms.Screen.FromPoint(new Drawing.Point(point.X, point.Y)).Bounds;
        _limitX = Math.Max(bounds.Width / 3, 50);
        _limitY = Math.Max(bounds.Height / 3, 50);
        // Kursor od razu parkujemy na środku monitora (i ukrywamy): przy krawędzi Windows przycina ruch w stronę drugiego
        // komputera (pt w haku stoi na krawędzi), a ruch w trakcie łączenia zbieramy i wysyłamy na start.
        // Przy przeciąganiu zostaje przy krawędzi — tam jest „łapacz”, a przesunięcie kursora przesunęłoby przeciągane okno.
        if (!held)
        {
            lock (_moveLock) { _pendingDx = 0; _pendingDy = 0; }
            _anchor = new Win32.POINT { X = bounds.X + bounds.Width / 2, Y = bounds.Y + bounds.Height / 2 };
            ShowHider(_anchor);
            Win32.SetCursorPos(_anchor.X, _anchor.Y);
            _parked = true;
            // Wolne łączenie (słabe Wi-Fi, kilka adresów do sprawdzenia): mysz nie może być „zamrożona” — po chwili kursor
            // wraca na krawędź, a przejście i tak nastąpi po połączeniu.
            _ = Task.Delay(1500).ContinueWith(_ =>
            {
                lock (_moveLock)
                {
                    if (!_parked || _active) return;
                    _parked = false;
                    _pendingDx = 0;
                    _pendingDy = 0;
                }
                HideHider();
                Win32.SetCursorPos(_edgePoint.X, _edgePoint.Y);
            });
        }
        _ = Task.Run(async () =>
        {
            try
            {
                var files = held ? await CatchDraggedAsync(point, target.Layout.Edge) : null;
                var session = await node.OpenSharedAsync(target.Peer, target.Host, target.Port, target.Layout.Edge.Opposite(), Math.Clamp(position, 0, 1),
                    target.Layout.Display);
                if (files != null)
                {
                    // Pliki: zapowiedź w sesji myszy + wysyłka osobno (bez kvm-drag po drugiej stronie — zwyczajnie do Pobranych).
                    var batch = Guid.NewGuid().ToString("N");
                    if (session.CanDrag) await session.SendDragAsync(batch, files.Select(f => System.IO.Path.GetFileName(f.TrimEnd('\\'))));
                    _ = Task.Run(() => node.SendFilesAsync(files, target.Peer, target.Host, target.Port, dragBatch: session.CanDrag ? batch : null)
                        .ContinueWith(t => { if (t.Exception?.InnerException is { } ex) Failed?.Invoke(ex.Message); }));
                }
                _localHeld = held;
                Capture(session, target.Peer.Name);
            }
            catch (Exception e)
            {
                _cooldown = DateTime.UtcNow.AddSeconds(3);
                if (_parked)
                {
                    _parked = false;
                    HideHider();
                    Win32.SetCursorPos(_edgePoint.X, _edgePoint.Y);
                }
                CloseCatcher();
                Failed?.Invoke(e.Message);
            }
            finally
            {
                _connecting = false;
            }
        });
        return _parked;
    }

    /// <summary>Kursor teraz u drugiego komputera albo w drodze — wtedy nie przyjmujemy jego wspólnej myszy.</summary>
    public bool Busy => _active || _connecting;

    // ------------------------------------------------------------------ przeciąganie plików przez krawędź (nadawca)

    [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int key);
    private DropCatcher? _catcher;
    private volatile bool _localHeld;

    /// <summary>Pokazuje „łapacz” pod kursorem i czeka chwilę, czy przeciąganie niesie pliki. null = nie pliki (np. okno, zaznaczenie).</summary>
    private async Task<List<string>?> CatchDraggedAsync(Win32.POINT point, ScreenEdge edge)
    {
        var ui = System.Windows.Application.Current.Dispatcher;
        var catcher = await ui.InvokeAsync(() =>
        {
            var c = new DropCatcher();
            c.PlaceAt(point.X, point.Y);
            return c;
        });
        _catcher = catcher;
        // Ruch o piksel w głąb ekranu i z powrotem — przeciąganie zauważa nowe okno pod kursorem.
        var (dx, dy) = edge switch { ScreenEdge.Right => (-1, 0), ScreenEdge.Left => (1, 0), ScreenEdge.Top => (0, 1), _ => (0, -1) };
        Win32.Send(Win32.Mouse(Win32.MOUSEEVENTF_MOVE, dx, dy));
        await Task.Delay(40);
        Win32.Send(Win32.Mouse(Win32.MOUSEEVENTF_MOVE, -dx, -dy));
        var winner = await Task.WhenAny(catcher.Files.Task, Task.Delay(400));
        if (winner == catcher.Files.Task) return catcher.Files.Task.Result;
        // Bez plików (np. przeciągane okno) łapacz zostaje — puszczenie u nas trafi w niego, a nie w przypadkowe okno przy krawędzi.
        return null;
    }

    private void CloseCatcher()
    {
        if (_catcher is not { } catcher) return;
        _catcher = null;
        catcher.Dispatcher.BeginInvoke(catcher.Close);
    }

    /// <summary>Przycisk był wciśnięty u nas przed przejęciem myszy, a jego puszczenie poszło do drugiego komputera —
    /// puszczamy go też tutaj (wstrzyknięte), żeby przeciąganie / zaznaczenie u nas się skończyło (upuszczenie na „łapacz” jest odrzucane).</summary>
    private void EndLocalPress()
    {
        if (!_localHeld) return;
        _localHeld = false;
        _ = Task.Run(async () =>
        {
            await Task.Delay(30);
            Win32.Send(Win32.Mouse(Win32.MOUSEEVENTF_LEFTUP));
            await Task.Delay(300);
            CloseCatcher();
        });
    }

    private void Capture(SharedInput session, string peerName)
    {
        _session = session;
        _queue = Channel.CreateUnbounded<InputEvent>(new UnboundedChannelOptions { SingleReader = true });
        var queue = _queue;
        if (!_parked)
        {
            // Bez wcześniejszego parkowania (przeciąganie albo wolne łączenie): ukrycie teraz, przy przejęciu.
            if (!_localHeld) ShowHider(_anchor);
            Win32.SetCursorPos(_anchor.X, _anchor.Y);
        }
        lock (_moveLock)
        {
            // Ruch z czasu łączenia idzie pierwszy, potem już na bieżąco.
            if (_pendingDx != 0 || _pendingDy != 0) queue.Writer.TryWrite(InputEvent.Rel(_pendingDx, _pendingDy));
            _pendingDx = 0;
            _pendingDy = 0;
            _active = true;
            _parked = false;
        }
        _ = Task.Run(async () =>
        {
            await foreach (var e in queue.Reader.ReadAllAsync())
            {
                try { await session.SendAsync(e); } catch (Exception) { break; }
            }
        });
        _ = Task.Run(async () => Release(await session.WaitForLeaveAsync()));
        Changed?.Invoke(peerName);
    }

    private void Enqueue(InputEvent e) => _queue?.Writer.TryWrite(e);

    private CursorHider? _hider;

    private void ShowHider(Win32.POINT point)
    {
        try
        {
            // Asynchronicznie: wołane z wątku haka myszy, który nie może czekać na okno (Windows wyłącza zbyt wolne haki).
            System.Windows.Application.Current.Dispatcher.InvokeAsync(() =>
            {
                _hider ??= new CursorHider();
                _hider.PlaceAt(point.X, point.Y);
            });
        }
        catch (Exception) { } // bez ukrycia kursor jest po prostu widoczny na środku ekranu
    }

    private void HideHider()
    {
        // Przez tę samą kolejkę co pokazanie — nawet gdy okienko jeszcze się nie pojawiło, zniknie zaraz po nim.
        try { System.Windows.Application.Current.Dispatcher.InvokeAsync(() => _hider?.Hide()); }
        catch (Exception) { }
    }

    /// <summary>Oddaje kursor temu komputerowi (przy krawędzi, w miejscu position).</summary>
    private void Release(double? position)
    {
        if (!_active) return;
        _parked = false;
        _active = false;
        _queue?.Writer.TryComplete();
        _queue = null;
        _session?.Dispose();
        _session = null;
        var p = Math.Clamp(position ?? 0.5, 0, 1);
        var layout = _layout;
        _cooldown = DateTime.UtcNow.AddMilliseconds(600);
        HideHider();
        Changed?.Invoke(null);
        if (_localHeld)
        {
            // Najpierw puszczenie u nas — jeszcze nad „łapaczem” (odrzuca upuszczenie), dopiero potem kursor wraca na ekran.
            _localHeld = false;
            Win32.Send(Win32.Mouse(Win32.MOUSEEVENTF_LEFTUP));
            _ = Task.Run(async () =>
            {
                await Task.Delay(200);
                MoveBack(layout, p);
                CloseCatcher();
            });
            return;
        }
        CloseCatcher();
        MoveBack(layout, p);
    }

    private static void MoveBack(KvmLayout? layout, double position)
    {
        if (layout == null) return;
        var (x, y) = layout.Entry(position, inset: 40);
        Win32.SetCursorPos(x, y);
    }

    public void Dispose() => Stop();
}
