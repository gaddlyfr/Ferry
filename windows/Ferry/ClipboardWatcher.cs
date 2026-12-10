using System.Runtime.InteropServices;
using System.Windows;
using System.IO;
using System.Windows.Interop;
using System.Windows.Media.Imaging;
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

    public event Action<ClipboardContent>? Copied;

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

    /// <summary>Wstawia zawartość z sieci (albo z historii) — bez odsyłania jej z powrotem.</summary>
    public void Write(ClipboardContent content)
    {
        for (int attempt = 0; attempt < 10; attempt++)
        {
            try
            {
                if (content.Png is { } png)
                {
                    var data = new DataObject();
                    data.SetData("PNG", new MemoryStream(png)); // przeglądarki i komunikatory czytają PNG z przezroczystością
                    var image = DecodePng(png);
                    if (image != null) data.SetImage(image);
                    Clipboard.SetDataObject(data, true);
                }
                else
                {
                    Clipboard.SetDataObject(content.Text ?? "", true);
                }
                _ownSequence = GetClipboardSequenceNumber();
                return;
            }
            catch (COMException)
            {
                Thread.Sleep(30); // schowek chwilowo zajęty przez inny program
            }
        }
    }

    /// <summary>Bieżąca zawartość: tekst albo obrazek; null, gdy coś innego (np. skopiowane pliki) albo za duże.</summary>
    public static ClipboardContent? Read()
    {
        for (int attempt = 0; attempt < 5; attempt++)
        {
            try
            {
                if (Clipboard.ContainsFileDropList()) return null;
                if (Clipboard.ContainsText())
                {
                    var text = Clipboard.GetText();
                    return text.Length > 0 && System.Text.Encoding.UTF8.GetByteCount(text) <= FerryNode.MaxClipboardBytes
                        ? ClipboardContent.FromText(text) : null;
                }
                byte[]? png = null;
                if (Clipboard.GetData("PNG") is MemoryStream stream) png = stream.ToArray();
                else if (Clipboard.ContainsImage() && Clipboard.GetImage() is { } bitmap) png = EncodePng(bitmap);
                return png != null && png.LongLength <= FerryNode.MaxImageBytes ? ClipboardContent.FromImage(png) : null;
            }
            catch (COMException)
            {
                Thread.Sleep(30);
            }
        }
        return null;
    }

    public static byte[] EncodePng(BitmapSource bitmap)
    {
        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(bitmap));
        using var output = new MemoryStream();
        encoder.Save(output);
        return output.ToArray();
    }

    public static BitmapSource? DecodePng(byte[] png)
    {
        try
        {
            var image = new BitmapImage();
            image.BeginInit();
            image.CacheOption = BitmapCacheOption.OnLoad;
            image.StreamSource = new MemoryStream(png);
            image.EndInit();
            image.Freeze();
            return image;
        }
        catch (Exception)
        {
            return null;
        }
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg != WM_CLIPBOARDUPDATE || !_enabled) return IntPtr.Zero;
        if (GetClipboardSequenceNumber() == _ownSequence) return IntPtr.Zero;
        if (Skipped.Any(IsClipboardFormatAvailable) || IsClipboardFormatAvailable(NoHistory)) return IntPtr.Zero;
        if (Read() is { } content) Copied?.Invoke(content);
        return IntPtr.Zero;
    }

    public void Dispose()
    {
        Enabled = false;
        _window.Dispose();
    }
}
