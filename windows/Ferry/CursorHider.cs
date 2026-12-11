using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;

namespace Ferry;

/// <summary>
/// Niewidoczne okienko pod zaparkowanym kursorem, gdy wspólna mysz steruje drugim komputerem: kursor stoi wtedy
/// na środku monitora (patrz <c>SharedMouse.Capture</c>) i bez tego byłby tam widać nieruchomą strzałkę.
/// </summary>
public sealed class CursorHider : Window
{
    private const int Size = 160;
    private static readonly IntPtr HWND_TOPMOST = new(-1);
    private const uint SWP_NOACTIVATE = 0x0010, SWP_SHOWWINDOW = 0x0040;

    [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int w, int h, uint flags);

    public CursorHider()
    {
        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = new SolidColorBrush(Color.FromArgb(1, 0, 0, 0)); // 1/255 — niewidoczne, ale „łapie” kursor
        Topmost = true;
        ShowInTaskbar = false;
        ShowActivated = false;
        ResizeMode = ResizeMode.NoResize;
        Cursor = Cursors.None;
    }

    /// <summary>Wyśrodkowane na punkcie (x, y) w pikselach ekranu.</summary>
    public void PlaceAt(int x, int y)
    {
        var handle = new WindowInteropHelper(this).EnsureHandle();
        Show();
        SetWindowPos(handle, HWND_TOPMOST, x - Size / 2, y - Size / 2, Size, Size, SWP_NOACTIVATE | SWP_SHOWWINDOW);
    }
}
