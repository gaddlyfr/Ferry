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
            if (msg == WM_HOTKEY && wParam == PasteId)
            {
                PastePressed?.Invoke();
                handled = true;
            }
            return IntPtr.Zero;
        });
    }

    // ------------------------------------------------------------------ Ctrl+Alt+V: wklej z drugiego komputera

    private const int PasteId = 0x4656;
    private const uint VK_V = 0x56;
    private bool _pasteRegistered;

    public event Action? PastePressed;

    public bool PasteEnabled
    {
        get => _pasteRegistered;
        set
        {
            if (value == _pasteRegistered) return;
            if (value) _pasteRegistered = RegisterHotKey(_window.Handle, PasteId, MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, VK_V);
            else
            {
                UnregisterHotKey(_window.Handle, PasteId);
                _pasteRegistered = false;
            }
        }
    }

    [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int key);

    /// <summary>Czeka, aż użytkownik puści Ctrl, Alt i Shift (inaczej wklejenie dałoby Ctrl+Alt+V), potem wysyła Ctrl+V.</summary>
    public static async Task PasteAsync()
    {
        for (int i = 0; i < 40 && new[] { 0x11, 0x12, 0x10 }.Any(k => (GetAsyncKeyState(k) & 0x8000) != 0); i++) await Task.Delay(25);
        const ushort VK_CONTROL = 0x11;
        Win32.Send(Win32.Key(VK_CONTROL, true, false), Win32.Key((ushort)VK_V, true, false),
            Win32.Key((ushort)VK_V, false, false), Win32.Key(VK_CONTROL, false, false));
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
        PasteEnabled = false;
        _window.Dispose();
    }
}
