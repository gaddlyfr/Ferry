using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text.Json.Nodes;

namespace Ferry.Core;

public enum TransferPhase { Started, Progress, Finished, Failed }

/// <summary>Zmiana stanu przesyłania (pasek postępu, historia).</summary>
public sealed record TransferUpdate(Guid Id, string PeerName, bool Incoming, TransferPhase Phase,
    int Files = 0, long Bytes = 0, IReadOnlyList<string>? Paths = null, string? Error = null);

/// <summary>Zdarzenia sieci dla interfejsu. Implementacja sama przenosi je na wątek interfejsu.</summary>
public interface IFerryHost
{
    /// <summary>Prośba o parowanie (przychodząca albo wychodząca) — zwraca decyzję użytkownika.</summary>
    Task<bool> ConfirmPairingAsync(Hello peer, string code, bool incoming, CancellationToken cancelled);
    void PairingEnded(string peerId);
    void Paired(PairedPeer peer);
    /// <summary>Zwraca false, gdy „Wspólny schowek” jest wyłączony.</summary>
    bool ReceivedClipboard(string text, PairedPeer from);
    bool AcceptsFiles { get; }
    void Transfer(TransferUpdate update);
}

/// <summary>Serwer i klient protokołu Ferry (docs/PROTOCOL.md).</summary>
public sealed class FerryNode(LocalIdentity identity, PeerStore store, string downloads, IFerryHost host) : IDisposable
{
    public const int DefaultPort = 47800;
    public const int ChunkSize = 256 * 1024;
    public const int MaxClipboardBytes = 1_048_576;

    public LocalIdentity Identity { get; } = identity;
    public PeerStore Store { get; } = store;
    public string Downloads { get; } = downloads;
    public int Port { get; private set; }

    private TcpListener? _listener;
    private int _pairing; // 0/1 — tylko jedno parowanie naraz
    private readonly CancellationTokenSource _stop = new();

    // ------------------------------------------------------------------ serwer

    /// <summary>Nasłuchuje na pierwszym wolnym porcie z zakresu (domyślnie 47800–47809).</summary>
    public void Start(int preferredPort = DefaultPort, int attempts = 10)
    {
        SocketException? last = null;
        for (int port = preferredPort; port < preferredPort + attempts; port++)
        {
            try
            {
                var listener = new TcpListener(IPAddress.IPv6Any, port);
                listener.Server.DualMode = true;
                listener.Start();
                _listener = listener;
                Port = port;
                _ = AcceptLoopAsync(listener);
                return;
            }
            catch (SocketException e)
            {
                last = e;
            }
        }
        throw last ?? new SocketException((int)SocketError.AddressAlreadyInUse);
    }

    private async Task AcceptLoopAsync(TcpListener listener)
    {
        while (!_stop.IsCancellationRequested)
        {
            TcpClient client;
            try
            {
                client = await listener.AcceptTcpClientAsync(_stop.Token);
            }
            catch (Exception)
            {
                return;
            }
            _ = Task.Run(() => HandleIncomingAsync(new FrameChannel(client)));
        }
    }

    private bool BeginPairing() => Interlocked.CompareExchange(ref _pairing, 1, 0) == 0;
    private void EndPairing() => Interlocked.Exchange(ref _pairing, 0);

    private async Task HandleIncomingAsync(FrameChannel channel)
    {
        using (channel)
        {
            try
            {
                channel.SetTimeout(TimeSpan.FromSeconds(10));
                var session = await Handshake.ServerAsync(channel, Identity, Store.KeyFor, BeginPairing);
                if (session.Mode == PairMode.Pair)
                {
                    try { await RunPairingAsync(session, channel.RemoteHost, null, incoming: true); }
                    finally { EndPairing(); }
                }
                else
                {
                    Store.Touch(session.Peer.Id, session.Peer.Name, channel.RemoteHost, null);
                    await ServeAsync(session);
                }
            }
            catch (Exception)
            {
                // Pojedyncze nieudane połączenie nie wymaga komunikatu.
            }
        }
    }

    /// <summary>Obsługa sparowanego połączenia: schowek i pliki (PROTOCOL 4).</summary>
    private async Task ServeAsync(Session session)
    {
        var peer = Store.Get(session.Peer.Id) ?? throw new FerryException(FerryError.NotPaired);
        var channel = session.Channel;
        FileReceiver? receiver = null;
        try
        {
            while (true)
            {
                channel.Frames.SetTimeout(TimeSpan.FromSeconds(30));
                var incoming = await channel.ReceiveAsync();
                if (incoming.Chunk is { } chunk)
                {
                    if (receiver == null) throw new FerryException(FerryError.Protocol, "dane bez pliku");
                    receiver.Append(chunk);
                    continue;
                }
                var message = incoming.Message!;
                switch (incoming.Type)
                {
                    case "clip":
                    {
                        var text = Str(message, "text") ?? throw new FerryException(FerryError.Protocol, "clip");
                        if (System.Text.Encoding.UTF8.GetByteCount(text) > MaxClipboardBytes)
                        {
                            await channel.SendAsync(Error("too-big"));
                            break;
                        }
                        var accepted = host.ReceivedClipboard(text, peer);
                        await channel.SendAsync(accepted ? Ok() : Error("disabled"));
                        break;
                    }
                    case "files":
                        if (!host.AcceptsFiles)
                        {
                            await channel.SendAsync(Error("disabled"));
                            break;
                        }
                        receiver?.Dispose();
                        receiver = new FileReceiver(Downloads, Guid.NewGuid(), peer.Name);
                        await channel.SendAsync(Ok());
                        host.Transfer(new TransferUpdate(receiver.TransferId, peer.Name, true, TransferPhase.Started,
                            Int(message, "count"), Long(message, "bytes")));
                        break;
                    case "file":
                    {
                        var name = Str(message, "name");
                        var size = Long(message, "size");
                        if (receiver == null || name == null || size < 0) throw new FerryException(FerryError.Protocol, "file");
                        receiver.Begin(name, size);
                        break;
                    }
                    case "file-end":
                    {
                        var hash = Str(message, "sha256");
                        if (receiver == null || hash == null) throw new FerryException(FerryError.Protocol, "file-end");
                        try
                        {
                            receiver.Finish(hash);
                            await channel.SendAsync(Ok());
                            host.Transfer(new TransferUpdate(receiver.TransferId, peer.Name, true, TransferPhase.Progress, Bytes: receiver.TotalBytes));
                        }
                        catch (FileReceiver.Failure failure)
                        {
                            await channel.SendAsync(Error(failure.Code));
                            host.Transfer(new TransferUpdate(receiver.TransferId, peer.Name, true, TransferPhase.Failed,
                                Error: FerryException.DescribeCode(failure.Code)));
                        }
                        break;
                    }
                    case "bye":
                        if (receiver is { Saved.Count: > 0 })
                            host.Transfer(new TransferUpdate(receiver.TransferId, peer.Name, true, TransferPhase.Finished,
                                Bytes: receiver.TotalBytes, Paths: receiver.Saved.ToList()));
                        return;
                    default:
                        throw new FerryException(FerryError.Protocol, "nieznana wiadomość");
                }
            }
        }
        finally
        {
            receiver?.Dispose();
        }
    }

    // ------------------------------------------------------------------ parowanie

    /// <summary>Wspólne dla obu stron: kod, decyzja użytkownika, wymiana pair-ok / pair-no (PROTOCOL 3.4).</summary>
    private async Task<PairedPeer> RunPairingAsync(Session session, string? remoteHost, int? remotePort, bool incoming)
    {
        if (session.Code == null || session.PairKey == null) throw new FerryException(FerryError.Protocol, "brak kodu");
        var channel = session.Channel;
        channel.Frames.SetTimeout(TimeSpan.FromSeconds(120));
        var peerId = session.Peer.Id;
        using var remoteDeclined = new CancellationTokenSource();

        // Decyzja drugiej strony może przyjść, zanim użytkownik kliknie — „nie” od razu chowa okienko.
        var remoteDecision = Task.Run(async () =>
        {
            var reply = await channel.ReceiveAsync();
            var ok = reply.Type == "pair-ok";
            if (!ok) remoteDeclined.Cancel();
            return ok;
        });
        bool accepted;
        try
        {
            accepted = await host.ConfirmPairingAsync(session.Peer, session.Code, incoming, remoteDeclined.Token);
        }
        catch (OperationCanceledException)
        {
            accepted = false;
        }
        try { await channel.SendAsync(new JsonObject { ["t"] = accepted ? "pair-ok" : "pair-no" }); } catch (FerryException) { }
        if (!accepted)
        {
            host.PairingEnded(peerId);
            channel.Dispose();
            throw new FerryException(FerryError.Declined);
        }
        bool theirs;
        try
        {
            theirs = await remoteDecision;
        }
        finally
        {
            host.PairingEnded(peerId);
        }
        if (!theirs) throw new FerryException(FerryError.Declined);
        var peer = new PairedPeer(peerId, session.Peer.Name, session.Peer.Platform, session.PairKey)
        {
            LastHost = remoteHost,
            LastPort = remotePort,
        };
        Store.Save(peer);
        host.Paired(peer);
        channel.Dispose();
        return peer;
    }

    /// <summary>Paruje z urządzeniem pod adresem (z wykrywania albo wpisanym ręcznie).</summary>
    public async Task<PairedPeer> PairAsync(string remoteHost, int port)
    {
        if (!BeginPairing()) throw new FerryException(FerryError.Remote, "busy");
        try
        {
            using var channel = await FrameChannel.ConnectAsync(remoteHost, port);
            channel.SetTimeout(TimeSpan.FromSeconds(10));
            var session = await Handshake.ClientAsync(channel, Identity, null);
            return await RunPairingAsync(session, remoteHost, port, incoming: false);
        }
        finally
        {
            EndPairing();
        }
    }

    // ------------------------------------------------------------------ klient (sparowany)

    private async Task<Session> OpenSessionAsync(PairedPeer peer, string remoteHost, int port)
    {
        var channel = await FrameChannel.ConnectAsync(remoteHost, port);
        channel.SetTimeout(TimeSpan.FromSeconds(10));
        try
        {
            var session = await Handshake.ClientAsync(channel, Identity, peer.Key);
            if (session.Peer.Id != peer.Id) throw new FerryException(FerryError.UnknownDevice);
            Store.Touch(peer.Id, session.Peer.Name, remoteHost, port);
            return session;
        }
        catch (FerryException e) when (e.Code == "unknown-device")
        {
            channel.Dispose();
            throw new FerryException(FerryError.UnknownDevice);
        }
        catch
        {
            channel.Dispose();
            throw;
        }
    }

    public async Task SendClipboardAsync(string text, PairedPeer peer, string remoteHost, int port)
    {
        if (System.Text.Encoding.UTF8.GetByteCount(text) > MaxClipboardBytes) throw new FerryException(FerryError.Remote, "too-big");
        var session = await OpenSessionAsync(peer, remoteHost, port);
        using var channel = session.Channel;
        channel.Frames.SetTimeout(TimeSpan.FromSeconds(30));
        await channel.SendAsync(new JsonObject { ["t"] = "clip", ["text"] = text });
        await channel.ExpectAsync("ok");
        try { await channel.SendAsync(new JsonObject { ["t"] = "bye" }); } catch (FerryException) { }
    }

    /// <summary>Wysyła pliki i foldery (rekurencyjnie, ze ścieżkami względnymi).</summary>
    public async Task SendFilesAsync(IEnumerable<string> paths, PairedPeer peer, string remoteHost, int port, Guid? transferId = null)
    {
        var items = FileSender.Collect(paths);
        if (items.Count == 0) return;
        var id = transferId ?? Guid.NewGuid();
        long total = items.Sum(i => i.Size);
        host.Transfer(new TransferUpdate(id, peer.Name, false, TransferPhase.Started, items.Count, total));
        try
        {
            var session = await OpenSessionAsync(peer, remoteHost, port);
            using var channel = session.Channel;
            channel.Frames.SetTimeout(TimeSpan.FromSeconds(30));
            await channel.SendAsync(new JsonObject { ["t"] = "files", ["count"] = items.Count, ["bytes"] = total });
            await channel.ExpectAsync("ok");
            long sent = 0;
            var lastReport = DateTime.MinValue;
            var buffer = new byte[ChunkSize];
            foreach (var item in items)
            {
                await channel.SendAsync(new JsonObject { ["t"] = "file", ["name"] = item.RelativePath, ["size"] = item.Size });
                using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
                await using (var stream = new FileStream(item.Path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 1 << 16, true))
                {
                    long remaining = item.Size;
                    while (remaining > 0)
                    {
                        int read = await stream.ReadAsync(buffer.AsMemory(0, (int)Math.Min(ChunkSize, remaining)));
                        if (read == 0) throw new FerryException(FerryError.Protocol, "plik się zmienił w trakcie wysyłania");
                        hash.AppendData(buffer, 0, read);
                        channel.Frames.SetTimeout(TimeSpan.FromSeconds(30));
                        await channel.SendChunkAsync(buffer.AsSpan(0, read));
                        remaining -= read;
                        sent += read;
                        if (DateTime.UtcNow - lastReport > TimeSpan.FromMilliseconds(150))
                        {
                            lastReport = DateTime.UtcNow;
                            host.Transfer(new TransferUpdate(id, peer.Name, false, TransferPhase.Progress, Bytes: sent));
                        }
                    }
                }
                await channel.SendAsync(new JsonObject { ["t"] = "file-end", ["sha256"] = FerryCrypto.Hex(hash.GetHashAndReset()) });
                channel.Frames.SetTimeout(TimeSpan.FromSeconds(60));
                await channel.ExpectAsync("ok");
            }
            try { await channel.SendAsync(new JsonObject { ["t"] = "bye" }); } catch (FerryException) { }
            host.Transfer(new TransferUpdate(id, peer.Name, false, TransferPhase.Finished, items.Count, sent, items.Select(i => i.Path).ToList()));
        }
        catch (Exception e)
        {
            host.Transfer(new TransferUpdate(id, peer.Name, false, TransferPhase.Failed, Error: e.Message));
            throw;
        }
    }

    // ------------------------------------------------------------------ pomocnicze

    private static JsonObject Ok() => new() { ["t"] = "ok" };
    private static JsonObject Error(string code) => new() { ["t"] = "error", ["code"] = code };

    internal static string? Str(JsonObject json, string key) =>
        json[key] is JsonValue v && v.TryGetValue<string>(out var s) ? s : null;

    internal static long Long(JsonObject json, string key)
    {
        if (json[key] is not JsonValue v) return -1;
        if (v.TryGetValue<long>(out var l)) return l;
        if (v.TryGetValue<double>(out var d)) return (long)d;
        return -1;
    }

    internal static int Int(JsonObject json, string key) => (int)Math.Clamp(Long(json, key), 0, int.MaxValue);

    public void Dispose()
    {
        _stop.Cancel();
        _listener?.Stop();
    }
}
