using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using Drawing = System.Drawing;
using Forms = System.Windows.Forms;

namespace Ferry;

/// <summary>Ciemny pasek tytułu (Windows 10 20H1+ / 11) i ciemne menu zasobnika.</summary>
public static class WindowTheme
{
    private const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
    private const int DWMWA_BORDER_COLOR = 34;
    private const int DWMWA_CAPTION_COLOR = 35;
    private const int DWMWA_TEXT_COLOR = 36;

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);

    /// <summary>Wywołać w konstruktorze okna (działa przy pierwszym pokazaniu).</summary>
    public static void Apply(Window window)
    {
        window.SourceInitialized += (_, _) =>
        {
            var hwnd = new WindowInteropHelper(window).Handle;
            Set(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, 1);
            // Kolory tylko na Windows 11 (na 10 atrybuty są ignorowane). COLORREF = 0x00BBGGRR.
            Set(hwnd, DWMWA_CAPTION_COLOR, 0x000C0A0A);
            Set(hwnd, DWMWA_BORDER_COLOR, 0x002C2525);
            Set(hwnd, DWMWA_TEXT_COLOR, 0x00F7F5F5);
        };
    }

    private static void Set(IntPtr hwnd, int attribute, int value)
    {
        try { DwmSetWindowAttribute(hwnd, attribute, ref value, sizeof(int)); }
        catch (Exception) { /* starszy Windows */ }
    }

    // ------------------------------------------------------------------ menu zasobnika (WinForms)

    public static void Apply(Forms.ContextMenuStrip menu)
    {
        menu.Renderer = new DarkRenderer();
        menu.BackColor = Colors.Menu;
        menu.ForeColor = Colors.Text;
        menu.ShowImageMargin = false;
        menu.Padding = new Forms.Padding(4);
        menu.Font = new Drawing.Font("Segoe UI", 9.5f);
        foreach (Forms.ToolStripItem item in menu.Items)
        {
            item.ForeColor = Colors.Text;
            if (item is Forms.ToolStripMenuItem) item.Padding = new Forms.Padding(6, 5, 6, 5);
        }
    }

    private static class Colors
    {
        public static readonly Drawing.Color Menu = Drawing.Color.FromArgb(0x1C, 0x1C, 0x22);
        public static readonly Drawing.Color Hover = Drawing.Color.FromArgb(0x2E, 0x2A, 0x3E);
        public static readonly Drawing.Color Border = Drawing.Color.FromArgb(0x38, 0x38, 0x42);
        public static readonly Drawing.Color Text = Drawing.Color.FromArgb(0xF5, 0xF5, 0xF7);
    }

    private sealed class DarkColors : Forms.ProfessionalColorTable
    {
        public override Drawing.Color ToolStripDropDownBackground => Colors.Menu;
        public override Drawing.Color MenuBorder => Colors.Border;
        public override Drawing.Color MenuItemBorder => Colors.Hover;
        public override Drawing.Color MenuItemSelected => Colors.Hover;
        public override Drawing.Color MenuItemSelectedGradientBegin => Colors.Hover;
        public override Drawing.Color MenuItemSelectedGradientEnd => Colors.Hover;
        public override Drawing.Color ImageMarginGradientBegin => Colors.Menu;
        public override Drawing.Color ImageMarginGradientMiddle => Colors.Menu;
        public override Drawing.Color ImageMarginGradientEnd => Colors.Menu;
        public override Drawing.Color SeparatorDark => Colors.Border;
        public override Drawing.Color SeparatorLight => Colors.Menu;
    }

    private sealed class DarkRenderer() : Forms.ToolStripProfessionalRenderer(new DarkColors())
    {
        protected override void OnRenderItemText(Forms.ToolStripItemTextRenderEventArgs e)
        {
            e.TextColor = Colors.Text;
            base.OnRenderItemText(e);
        }

        protected override void OnRenderSeparator(Forms.ToolStripSeparatorRenderEventArgs e)
        {
            using var pen = new Drawing.Pen(Colors.Border);
            int y = e.Item.Height / 2;
            e.Graphics.DrawLine(pen, 4, y, e.Item.Width - 4, y);
        }
    }
}
