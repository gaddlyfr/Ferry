using System.Runtime.InteropServices;
using System.Windows;
using System.IO;
using System.Windows.Interop;
using System.Windows.Media.Imaging;
using Ferry.Core;

namespace Ferry;

/// <summary>
/// Śledzi schowek (WM_CLIPBOARDUPDATE) i zgłasza nowy tekst (z formatowaniem RTF / HTML — PROTOCOL 7.6), obrazek albo
/// skopiowane pliki (7.7). Pomija menedżery haseł (formaty wykluczające z historii) i to, co wstawiono z sieci.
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
    /// <summary>Skopiowane pliki i foldery (np. Ctrl+C w Eksploratorze).</summary>
    public event Action<IReadOnlyList<string>>? FilesCopied;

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
                else if (content.IsRich)
                {
                    // Tekst z formatowaniem: programy biorą RTF albo HTML, a zwykły tekst zostaje dla reszty.
                    var data = new DataObject();
                    data.SetData(DataFormats.UnicodeText, content.Text ?? "");
                    if (content.Rtf is { } rtf) data.SetData(DataFormats.Rtf, System.Text.Encoding.Latin1.GetString(rtf));
                    if (content.Html is { } html)
                        data.SetData(DataFormats.Html, new MemoryStream(System.Text.Encoding.UTF8.GetBytes(ClipboardHtml.Wrap(html) + "\0")));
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

    /// <summary>Pliki z drugiego komputera (PROTOCOL 7.7): Ctrl+V w Eksploratorze je kopiuje.</summary>
    public void WriteFiles(IReadOnlyList<string> paths)
    {
        for (int attempt = 0; attempt < 10; attempt++)
        {
            try
            {
                var list = new System.Collections.Specialized.StringCollection();
                list.AddRange(paths.ToArray());
                var data = new DataObject();
                data.SetFileDropList(list);
                // DROPEFFECT_COPY — wklejenie kopiuje (nie przenosi) z folderu tymczasowego.
                data.SetData("Preferred DropEffect", new MemoryStream(BitConverter.GetBytes(1)));
                Clipboard.SetDataObject(data, true);
                _ownSequence = GetClipboardSequenceNumber();
                return;
            }
            catch (COMException)
            {
                Thread.Sleep(30);
            }
        }
    }

    /// <summary>Skopiowane pliki i foldery; null, gdy w schowku nie ma plików.</summary>
    public static List<string>? ReadFiles()
    {
        for (int attempt = 0; attempt < 5; attempt++)
        {
            try
            {
                if (!Clipboard.ContainsFileDropList()) return null;
                var list = Clipboard.GetFileDropList().Cast<string>().Where(p => File.Exists(p) || Directory.Exists(p)).ToList();
                return list.Count > 0 ? list : null;
            }
            catch (COMException)
            {
                Thread.Sleep(30);
            }
        }
        return null;
    }

    /// <summary>Bieżąca zawartość: tekst (z formatowaniem, jeśli jest) albo obrazek; null, gdy coś innego (np. skopiowane pliki) albo za duże.</summary>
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
                    if (text.Length == 0 || System.Text.Encoding.UTF8.GetByteCount(text) > FerryNode.MaxClipboardBytes) return null;
                    return ClipboardContent.FromText(text) with { Rtf = ReadRtf(), Html = ReadHtml() };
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

    /// <summary>RTF jako bajty (znaki 0–255 — tak jak w pliku .rtf).</summary>
    private static byte[]? ReadRtf()
    {
        if (!Clipboard.ContainsData(DataFormats.Rtf)) return null;
        return Clipboard.GetData(DataFormats.Rtf) switch
        {
            string text when text.Length > 0 => System.Text.Encoding.Latin1.GetBytes(text),
            MemoryStream stream => stream.ToArray(),
            _ => null,
        };
    }

    /// <summary>Fragment HTML z formatu CF_HTML.</summary>
    private static string? ReadHtml()
    {
        if (!Clipboard.ContainsData(DataFormats.Html)) return null;
        var raw = Clipboard.GetData(DataFormats.Html) switch
        {
            string text => text,
            MemoryStream stream => System.Text.Encoding.UTF8.GetString(stream.ToArray()).TrimEnd('\0'),
            _ => null,
        };
        return raw == null ? null : ClipboardHtml.Extract(raw);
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
        if (ReadFiles() is { } files) FilesCopied?.Invoke(files);
        else if (Read() is { } content) Copied?.Invoke(content);
        return IntPtr.Zero;
    }

    public void Dispose()
    {
        Enabled = false;
        _window.Dispose();
    }
}
