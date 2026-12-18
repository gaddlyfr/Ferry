using System.Text.Json.Nodes;
using System.Threading.Channels;

namespace Ferry.Core;

/// <summary>Podgląd ekranu, sterowanie i wspólna mysz (PROTOCOL 6.4, 6.5).</summary>
public sealed partial class FerryNode
{

    private async Task<bool> ServeScreenAsync(string type, JsonObject message, Session session, PairedPeer peer)
    {
        switch (type)
        {
            case "screen-start": await ServeScreenSessionAsync(message, session, peer); return true;
            case "displays":
            {
                // Lista ekranów przed screen-start (PROTOCOL 7.3); rozmowa trwa dalej.
                var source = session.Has(Caps.Displays) && host.RemoteAccessFor(peer) is { Source: { } s } a && (a.View || a.Control) ? s : null;
                var list = new JsonArray((source?.Displays ?? []).Select(d => (JsonNode)d.ToJson()).ToArray());
                await session.Channel.SendAsync(new JsonObject { ["t"] = "displays", ["list"] = list });
                return false;
            }
            case "kvm-start": await ServeSharedSessionAsync(message, session, peer); return true;
            default: return false;
        }
    }

    /// <summary>Klatki wysłane bez potwierdzenia (PROTOCOL 6.4).</summary>
    public const int FramesInFlight = 4;

    private async Task ServeScreenSessionAsync(JsonObject message, Session session, PairedPeer peer)
    {
        var channel = session.Channel;
        var access = session.Has(Caps.Screen) ? host.RemoteAccessFor(peer) : null;
        if (access is not { View: true, Source: { } source })
        {
            await channel.SendAsync(Error("disabled"));
            return;
        }
        var settings = ScreenSettings.From(message, ScreenSettings.Legacy);
        bool control = message["control"] is JsonValue c && c.TryGetValue<bool>(out var wanted) && wanted && access.Control && access.Sink != null;
        var codec = Str(message, "codec") == "h264" && session.Has(Caps.H264) && source.SupportsH264 ? ScreenCodec.H264 : ScreenCodec.Jpeg;
        if (codec == ScreenCodec.H264) source.RequestKeyframe();
        var first = await source.CaptureAsync(settings, codec);
        await channel.SendAsync(new JsonObject
        {
            ["t"] = "ok", ["control"] = control, ["w"] = first.Width, ["h"] = first.Height, ["codec"] = codec == ScreenCodec.H264 ? "h264" : "jpeg",
        });
        host.RemoteSession(peer, RemoteKind.Screen, true);
        using var timer = new HighResolutionTimer();
        var acks = Channel.CreateUnbounded<bool>();
        var slot = new FrameSlot();
        var queue = new FrameQueue();
        if (codec == ScreenCodec.H264) queue.Push(first, int.MaxValue); else slot.Put(first);
        // H.264 z kilku wątków: klatki z numerem idą do kolejki ściśle po kolei (czekają na brakującą poprzedniczkę).
        var reorder = new SortedDictionary<long, ScreenFrame>();
        long nextOrder = first.Order > 0 ? first.Order + 1 : 0;
        var lastProduced = DateTime.UtcNow;
        using var stop = new CancellationTokenSource();
        // Przechwytywanie + kodowanie: osobne zadania w tempie fps (dwa naraz na szybszych komputerach — kopia jednej
        // klatki nakłada się z kodowaniem poprzedniej); nieruchomy obraz nie trafia do bufora.
        // H.264 też dwa wątki: kopia ekranu i konwersja równolegle, samo kodowanie po kolei w źródle (numer Order).
        int workers = Environment.ProcessorCount >= 4 ? 2 : 1;
        long stamp = 0, newest = 0;
        var producers = Enumerable.Range(0, workers).Select(index => Task.Run(async () =>
        {
            await Task.Delay(TimeSpan.FromSeconds(index / (double)Math.Max(Volatile.Read(ref settings).Fps, 1) / workers), stop.Token);
            while (!stop.IsCancellationRequested)
            {
                var started = DateTime.UtcNow;
                var current = Volatile.Read(ref settings);
                // H.264: przy nieruchomym obrazie co 5 s klatka kluczowa (podtrzymanie, nowy obraz dla dekodera).
                if (codec == ScreenCodec.H264 && DateTime.UtcNow - lastProduced > TimeSpan.FromSeconds(5)) source.RequestKeyframe();
                var mine = Interlocked.Increment(ref stamp);
                var frame = await source.CaptureAsync(current, codec);
                if (!frame.IsRepeat)
                    lock (slot)
                    {
                        lastProduced = DateTime.UtcNow;
                        if (codec == ScreenCodec.H264)
                        {
                            // Kolejka dłuższa niż ~1 s — sieć nie nadąża: czyścimy i zaczynamy od klatki kluczowej.
                            if (frame.Order <= 0)
                            {
                                if (!queue.Push(frame, Math.Max(current.Fps, 10))) source.RequestKeyframe();
                            }
                            else
                            {
                                reorder[frame.Order] = frame;
                                if (nextOrder == 0) nextOrder = reorder.Keys.First();
                                while (reorder.Remove(nextOrder, out var ready))
                                {
                                    nextOrder++;
                                    if (!queue.Push(ready, Math.Max(current.Fps, 10))) source.RequestKeyframe();
                                }
                                // Poprzedniczka nie przyszła (błąd w wątku) — porzucamy zaległe, od nowa od klatki kluczowej.
                                if (reorder.Count > 8)
                                {
                                    reorder.Clear();
                                    nextOrder = 0;
                                    source.RequestKeyframe();
                                }
                            }
                        }
                        // Tylko nowsza od już wystawionej (drugi wątek mógł skończyć wcześniej).
                        else if (mine > newest) { newest = mine; slot.Put(frame); }
                    }
                var wait = TimeSpan.FromSeconds(workers / (double)current.Fps) - (DateTime.UtcNow - started);
                if (wait > TimeSpan.Zero) await Task.Delay(wait, stop.Token);
            }
        })).ToArray();
        var producer = Task.WhenAll(producers);
        // Wysyłka: najnowsza klatka, gdy w drodze jest mniej niż FramesInFlight.
        var sender = Task.Run(async () =>
        {
            int inFlight = 0, last = 0;
            while (!stop.IsCancellationRequested)
            {
                while (inFlight >= FramesInFlight)
                {
                    await acks.Reader.ReadAsync(stop.Token);
                    inFlight--;
                }
                ScreenFrame frame;
                if (codec == ScreenCodec.H264) frame = await queue.PopAsync(stop.Token);
                else
                {
                    if (await slot.NextAsync(last, TimeSpan.FromSeconds(5), stop.Token) is not { } next) continue;
                    last = next.Sequence;
                    frame = next.Frame;
                }
                var header = new JsonObject { ["t"] = "frame", ["w"] = frame.Width, ["h"] = frame.Height };
                if (codec == ScreenCodec.H264)
                {
                    header["codec"] = "h264";
                    header["key"] = frame.IsKey;
                }
                await channel.SendAsync(header);
                await channel.SendChunkAsync(frame.Jpeg);
                inFlight++;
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
                    case "screen-config":
                        Volatile.Write(ref settings, ScreenSettings.From(incoming.Message!, Volatile.Read(ref settings)));
                        if (codec == ScreenCodec.H264) source.RequestKeyframe();
                        break;
                    case "keyframe":
                        source.RequestKeyframe();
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
            try { await Task.WhenAll(producer, sender); } catch (Exception) { /* zakończone */ }
            if (control) access.Sink!.ReleaseAll();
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
        // Obie strony naraz nie sterują sobą nawzajem (PROTOCOL 6.5).
        if (access.SharedBusy)
        {
            await channel.SendAsync(Error("kvm-busy"));
            return;
        }
        await channel.SendAsync(Ok());
        host.RemoteSession(peer, RemoteKind.Shared, true);
        double position = FerryNode.Double(message, "pos") ?? 0.5;
        // Ekran, przez którego krawędź wjeżdża kursor (od 1.8.7); brak = jak wcześniej (cały pulpit).
        int? display = message["display"] is JsonValue d && d.TryGetValue<int>(out var id) && id is >= 0 and <= 15 ? id : null;
        sink.BeginShared(edge.Value, position, display, peer, pos =>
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
                    case "drag" when session.Has(Caps.KvmDrag) && DragFolder(Str(incoming.Message!, "batch")) != null:
                    {
                        var names = incoming.Message!["files"] is JsonArray list
                            ? list.OfType<JsonValue>().Select(v => v.TryGetValue<string>(out var s) ? s : null).OfType<string>().Take(1000).ToList()
                            : [];
                        sink.Drag(Str(incoming.Message!, "batch")!, names);
                        break;
                    }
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
    public async Task<RemoteScreen> OpenScreenAsync(PairedPeer peer, string remoteHost, int port, ScreenSettings? settings = null, bool control = false,
        ScreenCodec codec = ScreenCodec.H264)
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
            List<DisplayInfo> displays = [];
            var wanted = (settings ?? new ScreenSettings()).Clamped;
            if (session.Has(Caps.Displays))
            {
                await session.Channel.SendAsync(new JsonObject { ["t"] = "displays" });
                displays = DisplayInfo.ParseList(await session.Channel.ExpectAsync("displays"));
            }
            // Zapamiętany ekran mógł zniknąć (odłączony monitor) — wtedy główny.
            if (displays.All(d => d.Id != wanted.Display)) wanted = wanted with { Display = 0 };
            var start = new JsonObject { ["t"] = "screen-start", ["control"] = control };
            if (codec == ScreenCodec.H264 && session.Has(Caps.H264)) start["codec"] = "h264";
            wanted.WriteTo(start);
            await session.Channel.SendAsync(start);
            var reply = await session.Channel.ExpectAsync("ok");
            return new RemoteScreen(session.Channel, reply["control"] is JsonValue c && c.TryGetValue<bool>(out var b) && b,
                (int)Long(reply, "w"), (int)Long(reply, "h"))
            {
                CanConfigure = session.Has(Caps.ScreenConfig),
                Codec = Str(reply, "codec") == "h264" ? ScreenCodec.H264 : ScreenCodec.Jpeg,
                Displays = displays,
                Display = wanted.Display,
            };
        }
        catch
        {
            session.Channel.Dispose();
            throw;
        }
    }

    /// <summary>Ekrany drugiego komputera (do układu wspólnej myszy). Pusta lista = brak zgody albo starsza wersja.</summary>
    public async Task<List<DisplayInfo>> GetDisplaysAsync(PairedPeer peer, string remoteHost, int port)
    {
        var session = await OpenSessionAsync(peer, remoteHost, port);
        using var channel = session.Channel;
        if (!session.Has(Caps.Displays)) return [];
        await channel.SendAsync(new JsonObject { ["t"] = "displays" });
        var list = DisplayInfo.ParseList(await channel.ExpectAsync("displays"));
        try { await channel.SendAsync(new JsonObject { ["t"] = "bye" }); } catch (FerryException) { }
        return list;
    }

    /// <summary>Wspólna mysz: kursor wjeżdża na ekran drugiego komputera.</summary>
    public async Task<SharedInput> OpenSharedAsync(PairedPeer peer, string remoteHost, int port, ScreenEdge edge, double position, int? display = null)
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
            var start = new JsonObject { ["t"] = "kvm-start", ["edge"] = edge.Name(), ["pos"] = position };
            if (display is { } id) start["display"] = id; // ekran drugiej strony, przez którego krawędź wjeżdża kursor
            await session.Channel.SendAsync(start);
            await session.Channel.ExpectAsync("ok");
            return new SharedInput(session.Channel) { CanDrag = session.Has(Caps.KvmDrag) };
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
    /// <summary>Druga strona przyjmuje zmianę ustawień w trakcie.</summary>
    public bool CanConfigure { get; init; }
    /// <summary>Ekrany drugiego komputera (PROTOCOL 7.3) i wybrany teraz.</summary>
    public IReadOnlyList<DisplayInfo> Displays { get; init; } = [];
    public int Display { get; init; }
    /// <summary>Kodek wybrany przez drugą stronę.</summary>
    public ScreenCodec Codec { get; init; }

    /// <summary>H.264: dekoder się zgubił — prośba o klatkę kluczową.</summary>
    public async Task RequestKeyframeAsync()
    {
        if (Codec != ScreenCodec.H264) return;
        try { await Channel.SendAsync(new JsonObject { ["t"] = "keyframe" }); } catch (FerryException) { }
    }

    /// <summary>Nowa rozdzielczość / FPS / jakość bez ponownego łączenia.</summary>
    public async Task ConfigureAsync(ScreenSettings settings)
    {
        if (!CanConfigure) return;
        var message = new JsonObject { ["t"] = "screen-config" };
        settings.Clamped.WriteTo(message);
        try { await Channel.SendAsync(message); } catch (FerryException) { }
    }

    /// <summary>Odbiera klatki aż do zamknięcia; po każdej potwierdza (ack).</summary>
    public async Task ReceiveFramesAsync(Func<ScreenFrame, Task> onFrame)
    {
        while (true)
        {
            Channel.Frames.SetTimeout(TimeSpan.FromSeconds(30));
            var header = await Channel.ExpectAsync("frame");
            var data = await Channel.ReceiveAsync();
            if (data.Chunk == null) throw new FerryException(FerryError.Protocol, "klatka");
            // Potwierdzenie zaraz po odebraniu — wyświetlanie nie hamuje nadawcy.
            await Channel.SendAsync(new JsonObject { ["t"] = "ack" });
            var isH264 = FerryNode.Str(header, "codec") == "h264";
            bool isKey = !(header["key"] is JsonValue k && k.TryGetValue<bool>(out var key) && !key);
            await onFrame(new ScreenFrame(data.Chunk, (int)FerryNode.Long(header, "w"), (int)FerryNode.Long(header, "h"),
                Codec: isH264 ? ScreenCodec.H264 : ScreenCodec.Jpeg, IsKey: isKey));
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

    /// <summary>Co ile podtrzymanie, gdy mysz stoi (strona sterowana zamyka sesję po 120 s ciszy).</summary>
    public static readonly TimeSpan KeepAliveInterval = TimeSpan.FromSeconds(30);

    /// <summary>Podtrzymanie sesji (PROTOCOL 6.5) — nie rusza kursora i nie budzi ekranu drugiego komputera.</summary>
    public Task KeepAliveAsync() => Channel.SendAsync(InputEvent.Ping());

    /// <summary>Druga strona umie upuścić przeciągnięte pliki pod kursorem (PROTOCOL 7.5).</summary>
    public bool CanDrag { get; init; }

    /// <summary>Kursor wjechał z przeciąganymi plikami; same pliki idą osobno (files z polem drag = batch).</summary>
    public Task SendDragAsync(string batch, IEnumerable<string> names) =>
        Channel.SendAsync(new JsonObject { ["t"] = "drag", ["batch"] = batch, ["files"] = new JsonArray(names.Select(n => (JsonNode)n).ToArray()) });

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
