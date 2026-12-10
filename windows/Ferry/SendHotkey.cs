using System.Runtime.InteropServices;
using System.Windows.Interop;

namespace Ferry;

/// <summary>Globalny skrót Ctrl+Alt+F: wysyła pliki zaznaczone w aktywnym oknie Eksploratora.</summary>
public sealed class SendHotkey : IDisposable
{
    private const int WM_HOTKEY = 0x0312, Id = 0x4652;
    private const uint MOD_ALT = 0x1, MOD_CONTROL = 0x2, MOD_NOREPEAT = 0x4000, VK_F = 0x46;

    [DllImport("user32.dll")] private static extern bool RegisterHotKey(IntPtr hwnd, int id, uint mods, uint vk);
    [DllImport("user32.dll")] private static extern bool UnregisterHotKey(IntPtr hwnd, int id);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();

    private readonly HwndSource _window;
    private bool _registered;

    public event Action<List<string>>? Pressed;

    public SendHotkey()
    {
        _window = new HwndSource(new HwndSourceParameters("Ferry.Hotkey") { Width = 0, Height = 0, WindowStyle = 0, ParentWindow = new IntPtr(-3) });
        _window.AddHook((IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled) =>
        {
            if (msg == WM_HOTKEY && wParam == Id)
            {
                Pressed?.Invoke(ExplorerSelection(GetForegroundWindow()));
                handled = true;
            }
            return IntPtr.Zero;
        });
    }

    public bool Enabled
    {
        get => _registered;
        set
        {
            if (value == _registered) return;
            if (value)
            {
                _registered = RegisterHotKey(_window.Handle, Id, MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, VK_F);
            }
            else
            {
                UnregisterHotKey(_window.Handle, Id);
                _registered = false;
            }
        }
    }

    /// <summary>Zaznaczone pliki w oknie Eksploratora o danym uchwycie (pusta lista, gdy to nie Eksplorator).</summary>
    public static List<string> ExplorerSelection(IntPtr foreground)
    {
        var paths = new List<string>();
        try
        {
            var type = Type.GetTypeFromProgID("Shell.Application");
            if (type == null) return paths;
            dynamic shell = Activator.CreateInstance(type)!;
            foreach (dynamic window in shell.Windows())
            {
                try
                {
                    if ((IntPtr)(long)window.HWND != foreground) continue;
                    foreach (dynamic item in window.Document.SelectedItems()) paths.Add((string)item.Path);
                }
                catch (Exception) { /* okno bez folderu (np. Internet Explorer) */ }
            }
            Marshal.FinalReleaseComObject(shell);
        }
        catch (Exception) { /* brak COM — pusta lista */ }
        return paths;
    }

    public void Dispose()
    {
        Enabled = false;
        _window.Dispose();
    }
}
