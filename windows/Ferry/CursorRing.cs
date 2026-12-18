using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Shapes;

namespace Ferry;

/// <summary>Krótki pierścień wokół kursora po przejściu wspólnej myszy (jak CursorRing.swift na Macu) — od razu widać,
/// na którym ekranie jest kursor. Okienko przepuszcza kliknięcia i nie zabiera fokusu.</summary>
public sealed class CursorRing : Window
{
    private const int Size = 120; // piksele ekranu
    private static readonly TimeSpan Duration = TimeSpan.FromMilliseconds(600);
    private static readonly IntPtr HWND_TOPMOST = new(-1);
    private const uint SWP_NOACTIVATE = 0x0010, SWP_SHOWWINDOW = 0x0040;
    private const int GWL_EXSTYLE = -20, WS_EX_TRANSPARENT = 0x20, WS_EX_TOOLWINDOW = 0x80, WS_EX_NOACTIVATE = 0x08000000;

    [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int w, int h, uint flags);
    [DllImport("user32.dll")] private static extern int GetWindowLong(IntPtr hwnd, int index);
    [DllImport("user32.dll")] private static extern int SetWindowLong(IntPtr hwnd, int index, int value);

    private static CursorRing? _shared;
    private readonly Ellipse _ring;
    private readonly ScaleTransform _scale = new(1, 1);
    private readonly System.Windows.Threading.DispatcherTimer _hide;

    private CursorRing()
    {
        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = Brushes.Transparent;
        Topmost = true;
        ShowInTaskbar = false;
        ShowActivated = false;
        ResizeMode = ResizeMode.NoResize;
        IsHitTestVisible = false;
        _ring = new Ellipse
        {
            Stroke = (Brush)Application.Current.FindResource("Accent"),
            StrokeThickness = 4,
            Margin = new Thickness(8),
            Opacity = 0,
            RenderTransformOrigin = new Point(0.5, 0.5),
            RenderTransform = _scale,
        };
        Content = _ring;
        _hide = new System.Windows.Threading.DispatcherTimer { Interval = Duration };
        _hide.Tick += (_, _) =>
        {
            _hide.Stop();
            Hide();
        };
    }

    /// <summary>Pierścień w punkcie (x, y) w pikselach ekranu. Wątek UI.</summary>
    public static void Flash(int x, int y)
    {
        try
        {
            _shared ??= new CursorRing();
            _shared.Show(x, y);
        }
        catch (Exception) { } // tylko ozdoba — bez pierścienia nic się nie dzieje
    }

    private void Show(int x, int y)
    {
        var handle = new WindowInteropHelper(this).EnsureHandle();
        SetWindowLong(handle, GWL_EXSTYLE, GetWindowLong(handle, GWL_EXSTYLE) | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE);
        Show();
        SetWindowPos(handle, HWND_TOPMOST, x - Size / 2, y - Size / 2, Size, Size, SWP_NOACTIVATE | SWP_SHOWWINDOW);

        var ease = new CubicEase { EasingMode = EasingMode.EaseOut };
        var fade = new DoubleAnimationUsingKeyFrames { Duration = Duration };
        fade.KeyFrames.Add(new LinearDoubleKeyFrame(0, KeyTime.FromPercent(0)));
        fade.KeyFrames.Add(new LinearDoubleKeyFrame(1, KeyTime.FromPercent(0.15)));
        fade.KeyFrames.Add(new LinearDoubleKeyFrame(0, KeyTime.FromPercent(1)));
        _ring.BeginAnimation(OpacityProperty, fade);
        // Ograniczenie ruchu (animacje wyłączone w Windows): sam błysk, bez kurczenia się pierścienia.
        if (SystemParameters.ClientAreaAnimation)
        {
            var shrink = new DoubleAnimation(1.4, 0.35, Duration) { EasingFunction = ease };
            _scale.BeginAnimation(ScaleTransform.ScaleXProperty, shrink);
            _scale.BeginAnimation(ScaleTransform.ScaleYProperty, shrink);
        }
        _hide.Stop();
        _hide.Start();
    }
}
