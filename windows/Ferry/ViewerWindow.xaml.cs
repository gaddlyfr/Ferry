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

    public ViewerWindow(RemoteScreen screen, string name)
    {
        InitializeComponent();
        _screen = screen;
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
            await _screen.ReceiveFramesAsync(frame => Dispatcher.InvokeAsync(() =>
            {
                var image = new BitmapImage();
                image.BeginInit();
                image.CacheOption = BitmapCacheOption.OnLoad;
                image.StreamSource = new MemoryStream(frame.Jpeg);
                image.EndInit();
                Frame.Source = image;
                Status.Visibility = Visibility.Collapsed;
            }).Task);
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

    private void Send(InputEvent e) => _ = _screen.SendAsync(e);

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
