using System.Text;
using Ferry.Core;
using Xunit;

namespace Ferry.Core.Tests;

public sealed class ClipboardHtmlTests
{
    [Fact]
    public void WrapUsesUtf8ByteOffsets()
    {
        var html = "<b>Zażółć gęślą jaźń</b>";
        var cf = ClipboardHtml.Wrap(html);
        var bytes = Encoding.UTF8.GetBytes(cf);
        int Offset(string name) => int.Parse(cf.Split("\r\n").First(l => l.StartsWith(name + ":"))[(name.Length + 1)..]);
        Assert.Equal(html, Encoding.UTF8.GetString(bytes, Offset("StartFragment"), Offset("EndFragment") - Offset("StartFragment")));
        Assert.Equal(bytes.Length, Offset("EndHTML"));
        Assert.StartsWith("<html>", Encoding.UTF8.GetString(bytes, Offset("StartHTML"), 6));
        Assert.Equal(html, ClipboardHtml.Extract(cf));
    }

    [Fact]
    public void ExtractWithoutMarkersUsesHeaderOffsets()
    {
        var cf = ClipboardHtml.Wrap("<i>łódź</i>").Replace("<!--StartFragment-->", "<!--xxxxxxxxxxxxx-->").Replace("<!--EndFragment-->", "<!--yyyyyyyyyyy-->");
        Assert.Equal("<i>łódź</i>", ClipboardHtml.Extract(cf));
        Assert.Null(ClipboardHtml.Extract("zwykły tekst"));
    }
}
