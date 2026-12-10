using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;

namespace Ferry;

/// <summary>
/// Prawie niewidoczne okienko pod kursorem przy krawędzi ekranu: gdy ktoś przeciąga pliki (np. z Eksploratora) za krawędź
/// na drugi komputer, przeciąganie „wjeżdża” w to okienko i tak poznajemy ścieżki plików. Upuszczenie tutaj jest odrzucane
/// (przeciąganie w Eksploratorze kończy się bez zmian).
/// </summary>
public sealed class DropCatcher : Window
{
    private const int Size = 96;
    private static readonly IntPtr HWND_TOPMOST = new(-1);
    private const uint SWP_NOACTIVATE = 0x0010, SWP_SHOWWINDOW = 0x0040;

    [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int w, int h, uint flags);

    public TaskCompletionSource<List<string>> Files { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);

    public DropCatcher()
    {
        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = new SolidColorBrush(Color.FromArgb(1, 0, 0, 0)); // 1/255 — niewidoczne, ale przyjmuje przeciąganie
        Topmost = true;
        ShowInTaskbar = false;
        ShowActivated = false;
        ResizeMode = ResizeMode.NoResize;
        AllowDrop = true;
        DragEnter += OnDrag;
        DragOver += OnDrag;
        Drop += (_, e) =>
        {
            e.Effects = DragDropEffects.None;
            e.Handled = true;
        };
    }

    private void OnDrag(object sender, DragEventArgs e)
    {
        if (e.Data.GetData(DataFormats.FileDrop) is string[] paths && paths.Length > 0)
        {
            Files.TrySetResult(paths.ToList());
            e.Effects = DragDropEffects.Copy;
        }
        else
        {
            e.Effects = DragDropEffects.None;
        }
        e.Handled = true;
    }

    /// <summary>Wyśrodkowane na punkcie (x, y) w pikselach ekranu.</summary>
    public void PlaceAt(int x, int y)
    {
        var handle = new WindowInteropHelper(this).EnsureHandle();
        Show();
        SetWindowPos(handle, HWND_TOPMOST, x - Size / 2, y - Size / 2, Size, Size, SWP_NOACTIVATE | SWP_SHOWWINDOW);
    }
}
