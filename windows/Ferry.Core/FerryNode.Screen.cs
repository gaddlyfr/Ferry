using System.Text.Json.Nodes;
using System.Threading.Channels;

namespace Ferry.Core;

/// <summary>Podgląd ekranu, sterowanie i wspólna mysz (PROTOCOL 6.4, 6.5).</summary>
public sealed partial class FerryNode
{
    public const double MaxFramesPerSecond = 15;

    private async Task<bool> ServeScreenAsync(string type, JsonObject message, Session session, PairedPeer peer)
    {
        switch (type)
        {
            case "screen-start": await ServeScreenSessionAsync(message, session, peer); return true;
            case "kvm-start": await ServeSharedSessionAsync(message, session, peer); return true;
            default: return false;
        }
    }

    private async Task ServeScreenSessionAsync(JsonObject message, Session session, PairedPeer peer)
    {
        var channel = session.Channel;
        var access = session.Has(Caps.Screen) ? host.RemoteAccessFor(peer) : null;
        if (access is not { View: true, Source: { } source })
        {
            await channel.SendAsync(Error("disabled"));
            return;
        }
        int maxWidth = (int)Math.Clamp(Long(message, "maxWidth") is var w and > 0 ? w : 1600, 320, 3840);
        bool control = message["control"] is JsonValue c && c.TryGetValue<bool>(out var wanted) && wanted && access.Control && access.Sink != null;
        var first = await source.CaptureAsync(maxWidth);
        await channel.SendAsync(new JsonObject { ["t"] = "ok", ["control"] = control, ["w"] = first.Width, ["h"] = first.Height });
        host.RemoteSession(peer, RemoteKind.Screen, true);
        var acks = Channel.CreateUnbounded<bool>();
        using var stop = new CancellationTokenSource();
        var sender = Task.Run(async () =>
        {
            var frame = first;
            while (!stop.IsCancellationRequested)
            {
                var started = DateTime.UtcNow;
                frame ??= await source.CaptureAsync(maxWidth);
                await channel.SendAsync(new JsonObject { ["t"] = "frame", ["w"] = frame.Width, ["h"] = frame.Height });
                await channel.SendChunkAsync(frame.Jpeg);
                frame = null;
                await acks.Reader.ReadAsync(stop.Token);
                var wait = TimeSpan.FromSeconds(1 / MaxFramesPerSecond) - (DateTime.UtcNow - started);
                if (wait > TimeSpan.Zero) await Task.Delay(wait, stop.Token);
            }
        });
        try
        {
            while (true)
            {
                channel.Frames.SetTimeout(TimeSpan.FromSeconds(30));
                var incoming = await channel.ReceiveAsync();
                switch (incoming.Type)
                {
                    case "ack": acks.Writer.TryWrite(true); break;
                    case "input":
                        if (control && InputEvent.Parse(incoming.Message!) is { } e) access.Sink!.Apply(e, peer);
                        break;
                    case "bye": return;
                    case null: break;
                    default: throw new FerryException(FerryError.Protocol, "ekran");
                }
            }
        }
        finally
        {
            stop.Cancel();
            try { await sender; } catch (Exception) { /* zakończone */ }
            host.RemoteSession(peer, RemoteKind.Screen, false);
        }
    }

    private async Task ServeSharedSessionAsync(JsonObject message, Session session, PairedPeer peer)
    {
        var channel = session.Channel;
        var access = session.Has(Caps.Kvm) ? host.RemoteAccessFor(peer) : null;
        var edge = ScreenEdges.Parse(Str(message, "edge"));
        if (access is not { Control: true, Sink: { } sink } || edge == null)
        {
            await channel.SendAsync(Error("disabled"));
            return;
        }
        await channel.SendAsync(Ok());
        host.RemoteSession(peer, RemoteKind.Shared, true);
        double position = FerryNode.Double(message, "pos") ?? 0.5;
        sink.BeginShared(edge.Value, position, peer, pos =>
        {
            _ = channel.SendAsync(new JsonObject { ["t"] = "kvm-leave", ["pos"] = pos }).ContinueWith(_ => { });
        });
        try
        {
            while (true)
            {
                channel.Frames.SetTimeout(TimeSpan.FromSeconds(120));
                var incoming = await channel.ReceiveAsync();
                switch (incoming.Type)
                {
                    case "input":
                        if (InputEvent.Parse(incoming.Message!) is { } e) sink.Apply(e, peer);
                        break;
                    case "bye": return;
                    case null: break;
                    default: throw new FerryException(FerryError.Protocol, "kvm");
                }
            }
        }
        finally
        {
            sink.EndShared();
            host.RemoteSession(peer, RemoteKind.Shared, false);
        }
    }

    /// <summary>Podgląd ekranu drugiego komputera (opcjonalnie ze sterowaniem).</summary>
    public async Task<RemoteScreen> OpenScreenAsync(PairedPeer peer, string remoteHost, int port, int maxWidth = 1600, bool control = false)
    {
        var session = await OpenSessionAsync(peer, remoteHost, port);
        if (!session.Has(Caps.Screen))
        {
            session.Channel.Dispose();
            throw new FerryException(FerryError.Remote, "unsupported");
        }
        session.Channel.Frames.SetTimeout(TimeSpan.FromSeconds(15));
        try
        {
            await session.Channel.SendAsync(new JsonObject { ["t"] = "screen-start", ["maxWidth"] = maxWidth, ["control"] = control });
            var reply = await session.Channel.ExpectAsync("ok");
            return new RemoteScreen(session.Channel, reply["control"] is JsonValue c && c.TryGetValue<bool>(out var b) && b,
                (int)Long(reply, "w"), (int)Long(reply, "h"));
        }
        catch
        {
            session.Channel.Dispose();
            throw;
        }
    }

    /// <summary>Wspólna mysz: kursor wjeżdża na ekran drugiego komputera.</summary>
    public async Task<SharedInput> OpenSharedAsync(PairedPeer peer, string remoteHost, int port, ScreenEdge edge, double position)
    {
        var session = await OpenSessionAsync(peer, remoteHost, port);
        if (!session.Has(Caps.Kvm))
        {
            session.Channel.Dispose();
            throw new FerryException(FerryError.Remote, "unsupported");
        }
        session.Channel.Frames.SetTimeout(TimeSpan.FromSeconds(10));
        try
        {
            await session.Channel.SendAsync(new JsonObject { ["t"] = "kvm-start", ["edge"] = edge.Name(), ["pos"] = position });
            await session.Channel.ExpectAsync("ok");
            return new SharedInput(session.Channel);
        }
        catch
        {
            session.Channel.Dispose();
            throw;
        }
    }
}

/// <summary>Otwarta sesja podglądu po stronie oglądającego.</summary>
public sealed class RemoteScreen(SecureChannel channel, bool control, int width, int height) : IDisposable
{
    public SecureChannel Channel { get; } = channel;
    public bool Control { get; } = control;
    public int Width { get; } = width;
    public int Height { get; } = height;

    /// <summary>Odbiera klatki aż do zamknięcia; po każdej potwierdza (ack).</summary>
    public async Task ReceiveFramesAsync(Func<ScreenFrame, Task> onFrame)
    {
        while (true)
        {
            Channel.Frames.SetTimeout(TimeSpan.FromSeconds(30));
            var header = await Channel.ExpectAsync("frame");
            var data = await Channel.ReceiveAsync();
            if (data.Chunk == null) throw new FerryException(FerryError.Protocol, "klatka");
            await onFrame(new ScreenFrame(data.Chunk, (int)FerryNode.Long(header, "w"), (int)FerryNode.Long(header, "h")));
            await Channel.SendAsync(new JsonObject { ["t"] = "ack" });
        }
    }

    public async Task SendAsync(InputEvent e)
    {
        if (!Control) return;
        try { await Channel.SendAsync(e.ToJson()); } catch (FerryException) { }
    }

    public void Dispose()
    {
        _ = Channel.SendAsync(new JsonObject { ["t"] = "bye" }).ContinueWith(_ => Channel.Dispose());
    }
}

/// <summary>Otwarta sesja wspólnej myszy po stronie sterującej.</summary>
public sealed class SharedInput(SecureChannel channel) : IDisposable
{
    public SecureChannel Channel { get; } = channel;

    public Task SendAsync(InputEvent e) => Channel.SendAsync(e.ToJson());

    /// <summary>Czeka, aż kursor wyjedzie z drugiego ekranu; pozycja 0…1 (null = połączenie zerwane).</summary>
    public async Task<double?> WaitForLeaveAsync()
    {
        while (true)
        {
            Channel.Frames.SetTimeout(TimeSpan.FromHours(1));
            Incoming incoming;
            try { incoming = await Channel.ReceiveAsync(); } catch (FerryException) { return null; }
            if (incoming.Type == "kvm-leave")
                return FerryNode.Double(incoming.Message!, "pos") ?? 0.5;
        }
    }

    public void Dispose()
    {
        _ = Channel.SendAsync(new JsonObject { ["t"] = "bye" }).ContinueWith(_ => Channel.Dispose());
    }
}
