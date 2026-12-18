using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace Ferry.Core;

/// <summary>Format „HTML Format” schowka Windows (CF_HTML): nagłówek z przesunięciami w bajtach UTF-8 + dokument
/// ze znacznikami fragmentu. W protokole (PROTOCOL 7.6) idzie sam HTML — tu zamiana w obie strony.</summary>
public static partial class ClipboardHtml
{
    private const string StartMarker = "<!--StartFragment-->", EndMarker = "<!--EndFragment-->";

    /// <summary>HTML z drugiego komputera → CF_HTML do schowka Windows.</summary>
    public static string Wrap(string html)
    {
        // Stała długość nagłówka (liczby 10-cyfrowe) — najpierw wzór, potem podstawienie przesunięć.
        const string header = "Version:0.9\r\nStartHTML:{0:D10}\r\nEndHTML:{1:D10}\r\nStartFragment:{2:D10}\r\nEndFragment:{3:D10}\r\n";
        var prefix = "<html><body>\r\n" + StartMarker;
        var suffix = EndMarker + "\r\n</body></html>";
        int headerBytes = Encoding.UTF8.GetByteCount(string.Format(CultureInfo.InvariantCulture, header, 0, 0, 0, 0));
        int startHtml = headerBytes;
        int startFragment = startHtml + Encoding.UTF8.GetByteCount(prefix);
        int endFragment = startFragment + Encoding.UTF8.GetByteCount(html);
        int endHtml = endFragment + Encoding.UTF8.GetByteCount(suffix);
        return string.Format(CultureInfo.InvariantCulture, header, startHtml, endHtml, startFragment, endFragment) + prefix + html + suffix;
    }

    /// <summary>CF_HTML ze schowka Windows → sam fragment HTML (null, gdy to nie wygląda na CF_HTML).</summary>
    public static string? Extract(string cfHtml)
    {
        int start = cfHtml.IndexOf(StartMarker, StringComparison.OrdinalIgnoreCase);
        int end = cfHtml.IndexOf(EndMarker, StringComparison.OrdinalIgnoreCase);
        if (start >= 0 && end > start) return cfHtml[(start + StartMarker.Length)..end];
        // Bez znaczników: przesunięcia z nagłówka (w bajtach UTF-8).
        if (Offset(cfHtml, "StartFragment") is not { } from || Offset(cfHtml, "EndFragment") is not { } to) return null;
        var bytes = Encoding.UTF8.GetBytes(cfHtml);
        if (from < 0 || to > bytes.Length || to < from) return null;
        return Encoding.UTF8.GetString(bytes, from, to - from);
    }

    private static int? Offset(string text, string name)
    {
        var match = Regex.Match(text, $@"^{name}:(-?\d+)", RegexOptions.Multiline);
        return match.Success && int.TryParse(match.Groups[1].Value, out var value) ? value : null;
    }
}
