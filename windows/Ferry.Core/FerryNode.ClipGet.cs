using System.Security.Cryptography;
using System.Text.Json.Nodes;

namespace Ferry.Core;

/// <summary>Schowek na żądanie (PROTOCOL 7.2): drugi komputer pobiera nasz schowek, gdy o to poprosi.</summary>
public sealed partial class FerryNode
{
    /// <summary>Odczyt schowka tego komputera. Sam delegat null = pobieranie wyłączone („disabled”), wynik null = pusty („empty”).</summary>
    public Func<ClipboardContent?>? ClipboardProvider { get; set; }

    private async Task<bool> ServeClipGetAsync(string type, Session session)
    {
        if (type != "clip-get") return false;
        var channel = session.Channel;
        if (ClipboardProvider is not { } provider) { await channel.SendAsync(Error("disabled")); return true; }
        var content = provider();
        if (content == null || content.Text == null && content.Png == null) { await channel.SendAsync(Error("empty")); return true; }
        if (content.Png is { } png)
        {
            if (png.LongLength > MaxImageBytes || !session.Has(Caps.ClipImage)) { await channel.SendAsync(Error("too-big")); return true; }
            await channel.SendAsync(new JsonObject { ["t"] = "clip-image", ["format"] = "png", ["size"] = png.Length });
            for (int offset = 0; offset < png.Length; offset += ChunkSize)
                await channel.SendChunkAsync(png.AsSpan(offset, Math.Min(ChunkSize, png.Length - offset)));
            await channel.SendAsync(new JsonObject { ["t"] = "clip-image-end", ["sha256"] = FerryCrypto.Hex(SHA256.HashData(png)) });
        }
        else
        {
            if (System.Text.Encoding.UTF8.GetByteCount(content.Text!) > MaxClipboardBytes) { await channel.SendAsync(Error("too-big")); return true; }
            await channel.SendAsync(ClipMessage(content, session.Has(Caps.ClipRich)));
        }
        return true;
    }

    /// <summary>Pobiera schowek drugiego komputera. Błędy: „empty”, „disabled”, „unsupported” (starsza wersja).</summary>
    public async Task<ClipboardContent> GetClipboardAsync(PairedPeer peer, string remoteHost, int port)
    {
        var session = await OpenSessionAsync(peer, remoteHost, port);
        using var channel = session.Channel;
        if (!session.Has(Caps.ClipGet)) throw new FerryException(FerryError.Remote, "unsupported");
        channel.Frames.SetTimeout(TimeSpan.FromSeconds(30));
        await channel.SendAsync(new JsonObject { ["t"] = "clip-get" });
        var first = await channel.ReceiveAsync();
        ClipboardContent result;
        switch (first.Type)
        {
            case "clip":
                result = ClipboardContent.FromMessage(Str(first.Message!, "text") ?? throw new FerryException(FerryError.Protocol, "clip"),
                    first.Message!, session.Has(Caps.ClipRich));
                break;
            case "clip-image":
            {
                var size = Long(first.Message!, "size");
                if (size < 0 || size > MaxImageBytes) throw new FerryException(FerryError.Remote, "too-big");
                var image = new ImageReceiver(size);
                while (true)
                {
                    var next = await channel.ReceiveAsync();
                    if (next.Chunk is { } chunk) { image.Append(chunk); continue; }
                    if (next.Type != "clip-image-end") throw new FerryException(FerryError.Protocol, "clip-image-end");
                    var png = image.Finish(Str(next.Message!, "sha256") ?? "") ?? throw new FerryException(FerryError.Remote, "checksum");
                    result = ClipboardContent.FromImage(png);
                    break;
                }
                break;
            }
            case "error":
                throw new FerryException(FerryError.Remote, Str(first.Message!, "code") ?? "?");
            default:
                throw new FerryException(FerryError.Protocol, "clip-get");
        }
        try { await channel.SendAsync(new JsonObject { ["t"] = "bye" }); } catch (FerryException) { }
        return result;
    }
}
