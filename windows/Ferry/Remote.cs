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

    /// <summary>Kursor wjechał wspólną myszą w punkcie (x, y) — do podświetlenia (wątek sieci).</summary>
    public Action<int, int>? Entered { get; set; }

    /// <summary>Ten komputer się blokuje / usypia, gdy steruje nim drugi: kursor wraca do niego (kvm-leave).</summary>
    public void LeaveShared()
    {
        Action<double>? leave;
        lock (_lock)
        {
            leave = _shared?.OnLeave;
            _shared = null;
        }
        leave?.Invoke(0.5);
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
                Entered?.Invoke(ex, ey);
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
            Entered?.Invoke(x, y);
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
