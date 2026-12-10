using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using Ferry.Core;

namespace Ferry;

/// <summary>
/// Śledzi schowek (WM_CLIPBOARDUPDATE) i zgłasza nowy tekst. Pomija menedżery haseł (formaty wykluczające z historii)
/// i tekst wstawiony z sieci.
/// </summary>
public sealed class ClipboardWatcher : IDisposable
{
    private const int WM_CLIPBOARDUPDATE = 0x031D;

    [DllImport("user32.dll", SetLastError = true)] private static extern bool AddClipboardFormatListener(IntPtr hwnd);
    [DllImport("user32.dll", SetLastError = true)] private static extern bool RemoveClipboardFormatListener(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern uint GetClipboardSequenceNumber();
    [DllImport("user32.dll")] private static extern bool IsClipboardFormatAvailable(uint format);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern uint RegisterClipboardFormat(string name);

    private static readonly uint[] Skipped =
    [
        RegisterClipboardFormat("ExcludeClipboardContentFromMonitorProcessing"),
        RegisterClipboardFormat("Clipboard Viewer Ignore"),
    ];
    private static readonly uint NoHistory = RegisterClipboardFormat("CanIncludeInClipboardHistory");

    private readonly HwndSource _window;
    private uint _ownSequence;
    private bool _enabled;

    public event Action<string>? TextCopied;

    public ClipboardWatcher()
    {
        // Niewidoczne okno-odbiorca komunikatów.
        _window = new HwndSource(new HwndSourceParameters("Ferry.Clipboard") { Width = 0, Height = 0, WindowStyle = 0, ParentWindow = new IntPtr(-3) });
        _window.AddHook(WndProc);
    }

    public bool Enabled
    {
        get => _enabled;
        set
        {
            if (value == _enabled) return;
            _enabled = value;
            if (value) AddClipboardFormatListener(_window.Handle);
            else RemoveClipboardFormatListener(_window.Handle);
        }
    }

    /// <summary>Wstawia tekst z sieci — bez odsyłania go z powrotem.</summary>
    public void Write(string text)
    {
        for (int attempt = 0; attempt < 10; attempt++)
        {
            try
            {
                Clipboard.SetDataObject(text, true);
                _ownSequence = GetClipboardSequenceNumber();
                return;
            }
            catch (COMException)
            {
                Thread.Sleep(30); // schowek chwilowo zajęty przez inny program
            }
        }
    }

    public static string? ReadText()
    {
        for (int attempt = 0; attempt < 5; attempt++)
        {
            try
            {
                return Clipboard.ContainsText() ? Clipboard.GetText() : null;
            }
            catch (COMException)
            {
                Thread.Sleep(30);
            }
        }
        return null;
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg != WM_CLIPBOARDUPDATE || !_enabled) return IntPtr.Zero;
        if (GetClipboardSequenceNumber() == _ownSequence) return IntPtr.Zero;
        if (Skipped.Any(IsClipboardFormatAvailable) || IsClipboardFormatAvailable(NoHistory)) return IntPtr.Zero;
        var text = ReadText();
        if (string.IsNullOrEmpty(text) || System.Text.Encoding.UTF8.GetByteCount(text) > FerryNode.MaxClipboardBytes) return IntPtr.Zero;
        TextCopied?.Invoke(text);
        return IntPtr.Zero;
    }

    public void Dispose()
    {
        Enabled = false;
        _window.Dispose();
    }
}
