using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text.Json.Nodes;

namespace Ferry.Core;

public enum TransferPhase { Started, Progress, Finished, Failed, Retrying }

/// <summary>Zawartość schowka: tekst (opcjonalnie z formatowaniem RTF / HTML — PROTOCOL 7.6) albo obrazek PNG.</summary>
public sealed record ClipboardContent(string? Text, byte[]? Png)
{
    /// <summary>Formatowanie tego samego tekstu (clip-rich): RTF i/lub fragment HTML (sam znacznik, bez nagłówka CF_HTML).</summary>
    public byte[]? Rtf { get; init; }
    public string? Html { get; init; }

    public static ClipboardContent FromText(string text) => new(text, null);
    public static ClipboardContent FromImage(byte[] png) => new(null, png);
    public bool IsImage => Png != null;
    public bool IsRich => Rtf != null || Html != null;

    public bool Same(ClipboardContent? other) =>
        other != null && Text == other.Text && (Png == null ? other.Png == null : other.Png != null && Png.AsSpan().SequenceEqual(other.Png));

    /// <summary>Z wiadomości „clip”: tekst z formatowaniem albo sam tekst (bez pól rtf / html albo bez clip-rich).</summary>
    public static ClipboardContent FromMessage(string text, JsonObject message, bool rich)
    {
        if (!rich) return FromText(text);
        byte[]? rtf = null;
        if (FerryNode.Str(message, "rtf") is { } encoded)
        {
            try { rtf = Convert.FromBase64String(encoded); } catch (FormatException) { }
        }
        return new ClipboardContent(text, null) { Rtf = rtf, Html = FerryNode.Str(message, "html") };
    }
}

/// <summary>Zmiana stanu przesyłania (pasek postępu, historia).</summary>
public sealed record TransferUpdate(Guid Id, string PeerName, bool Incoming, TransferPhase Phase,
    int Files = 0, long Bytes = 0, IReadOnlyList<string>? Paths = null, string? Error = null)
{
    /// <summary>Id sparowanego urządzenia (historia, „Wyślij ponownie”).</summary>
    public string? PeerId { get; init; }
    /// <summary>Przesyłka w grupie (PROTOCOL 9.6) — w historii i w oknie „Sieć” przy kulce grupy.</summary>
    public string? GroupId { get; init; }
}

/// <summary>Zdarzenia sieci dla interfejsu. Implementacja sama przenosi je na wątek interfejsu.</summary>
public interface IFerryHost
{
    /// <summary>Prośba o parowanie (przychodząca albo wychodząca) — zwraca decyzję użytkownika.</summary>
    Task<bool> ConfirmPairingAsync(Hello peer, string code, bool incoming, CancellationToken cancelled);
    void PairingEnded(string peerId);
    void Paired(PairedPeer peer);
    /// <summary>Zwraca false, gdy „Wspólny schowek” jest wyłączony.</summary>
    bool ReceivedClipboard(ClipboardContent content, PairedPeer from);
    bool AcceptsFiles { get; }
    /// <summary>Przyjmuj pliki skopiowane do schowka po drugiej stronie (PROTOCOL 7.7): wspólny schowek i „pliki w schowku” włączone.</summary>
    bool AcceptsClipboardFiles => false;
    /// <summary>Folder synchronizowany z tym urządzeniem; null = synchronizacja z nim wyłączona.</summary>
    SyncFolder? SyncFolderFor(PairedPeer peer);
    /// <summary>Druga strona zmieniła coś w swoim folderze — prowadzący powinien zsynchronizować.</summary>
    void SyncPoked(PairedPeer peer);
    /// <summary>Co wolno temu urządzeniu: oglądać ekran, sterować; źródło klatek i wykonawca zdarzeń.</summary>
    RemoteAccess? RemoteAccessFor(PairedPeer peer);
    /// <summary>Ktoś zaczął / skończył oglądać ten ekran albo sterować — do wskaźnika.</summary>
    void RemoteSession(PairedPeer peer, RemoteKind kind, bool active);
    void Transfer(TransferUpdate update);

    /// <summary>„Pytaj przed przyjęciem plików” (PROTOCOL 8.1): decyzja użytkownika w ciągu <paramref name="timeout"/>, potem odmowa.</summary>
    Task<bool> ApproveFilesAsync(int count, long bytes, PairedPeer from, TimeSpan timeout) => Task.FromResult(true);
    /// <summary>„Pytaj przed zmianą plików w Ferry Sync” (PROTOCOL 8.2): prowadzący chce nadpisać albo usunąć mój plik.</summary>
    Task<bool> ApproveSyncChangeAsync(string path, bool deletion, PairedPeer from, TimeSpan timeout) => Task.FromResult(true);
    /// <summary>false = ten komputer jest rozłączony (sparowany, ale nic z nim nie wymieniamy) — dostaje błąd „paused” (PROTOCOL 8.5).</summary>
    bool AllowsSessionFrom(string peerId) => true;
    /// <summary>Druga strona nas rozłączyła (pause) albo połączyła (resume). reason: null = kliknięcie, „auto”, „quit” (PROTOCOL 8.6).</summary>
    void PeerPaused(string peerId, bool paused, string? reason) { }

    // Grupy (PROTOCOL 9)
    /// <summary>Komputer dołączył do grupy przez ten (albo ten przez niego).</summary>
    void JoinedGroup(string group, PairedPeer peer, bool incoming) { }
    /// <summary>Błędny PIN w grupie (od drugiej strony albo jej potwierdzenie się nie zgadza).</summary>
    void GroupPinFailed(string group, bool locked) { }
    /// <summary>Sparowany komputer wyszedł z grupy (group-leave).</summary>
    void PeerLeftGroup(string peerId, string group) { }
    /// <summary>Wspólny folder grupy (9.7) — null, gdy tu wyłączony albo komputer nie jest członkiem tej grupy.</summary>
    SyncFolder? GroupSyncFolderFor(string group, PairedPeer peer) => null;
    /// <summary>Członek grupy prosi o rundę synchronizacji folderu grupy.</summary>
    void GroupSyncPoked(PairedPeer peer, string group) { }
    /// <summary>Członek grupy zaczął albo skończył nadawać ekran grupie (group-stream, 9.8).</summary>
    void GroupStream(string peerId, string group, bool on) { }
}

/// <summary>Serwer i klient protokołu Ferry (docs/PROTOCOL.md).</summary>
public sealed partial class FerryNode(LocalIdentity identity, PeerStore store, string downloads, IFerryHost host) : IDisposable
{
    public const int DefaultPort = 47800;
    public const int ChunkSize = 256 * 1024;
    public const int MaxClipboardBytes = 1_048_576;
    /// <summary>Pliki do tej wielkości idą w potoku (PROTOCOL 7.8) — wiele małych plików bez dwóch okrążeń sieci na każdy.</summary>
    public const long PipelineMaxSize = 1024 * 1024;
    /// <summary>Najwięcej plików w potoku bez odebranego „ok”.</summary>
    public const int PipelineWindow = 32;

    /// <summary>Wiadomość „clip” z tekstem; formatowanie tylko dla strony z clip-rich i gdy całość mieści się w jednej ramce.</summary>
    public static JsonObject ClipMessage(ClipboardContent content, bool rich)
    {
        var text = content.Text ?? throw new FerryException(FerryError.Protocol, "clip");
        if (System.Text.Encoding.UTF8.GetByteCount(text) > MaxClipboardBytes) throw new FerryException(FerryError.Remote, "too-big");
        var message = new JsonObject { ["t"] = "clip", ["text"] = text };
        if (!rich || !content.IsRich) return message;
        var withFormat = (JsonObject)message.DeepClone();
        if (content.Rtf != null) withFormat["rtf"] = Convert.ToBase64String(content.Rtf);
        if (content.Html != null) withFormat["html"] = content.Html;
        // Zapas na szyfrowanie i nagłówek ramki; za duże formatowanie — sam tekst.
        return System.Text.Encoding.UTF8.GetByteCount(withFormat.ToJsonString()) <= FrameChannel.MaxPayload - 1024 ? withFormat : message;
    }

    /// <summary>Pliki skopiowane do schowka po drugiej stronie dotarły (PROTOCOL 7.7): ścieżki w folderze tymczasowym.</summary>
    public event Action<IReadOnlyList<string>, PairedPeer>? ClipboardFilesReceived;
    public const long MaxImageBytes = 32L * 1_048_576;

    /// <summary>Opóźnienia kolejnych prób po zerwaniu połączenia (PROTOCOL 6.1).</summary>
    public static TimeSpan[] RetryDelays { get; set; } = [TimeSpan.FromSeconds(2), TimeSpan.FromSeconds(5), TimeSpan.FromSeconds(10)];
    /// <summary>Tylko testy: zerwij połączenie po tylu wysłanych bajtach danych (raz).</summary>
    public long? TestDropAfterBytes { get; set; }
    /// <summary>Tylko testy: ile bajtów danych plików naprawdę wysłano.</summary>
    public long TestBytesOnWire { get; private set; }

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
        for (int port = preferredPort; port < preferredPort + Math.Max(attempts, 1); port++)
        {
            try
            {
                var listener = new TcpListener(IPAddress.IPv6Any, port);
                listener.Server.DualMode = true;
                listener.Start();
                _listener = listener;
                Port = ((IPEndPoint)listener.LocalEndpoint).Port;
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

    /// <summary>Przyjmuje połączenia. Pojedynczy błąd (np. ConnectionReset, gdy klient zerwał połączenie przed przyjęciem)
    /// nie kończy już nasłuchu — wcześniej Windows po takim błędzie na stałe przestawał przyjmować połączenia (pomagał restart).
    /// Gdy gniazdo naprawdę padło (zmiana sieci), nasłuch jest uruchamiany ponownie na tym samym porcie.</summary>
    private async Task AcceptLoopAsync(TcpListener listener)
    {
        var failures = 0;
        while (!_stop.IsCancellationRequested)
        {
            TcpClient client;
            try
            {
                client = await listener.AcceptTcpClientAsync(_stop.Token);
                failures = 0;
            }
            catch (OperationCanceledException)
            {
                return;
            }
            catch (Exception) when (!_stop.IsCancellationRequested)
            {
                if (!ReferenceEquals(_listener, listener)) return; // zastąpiony nowym
                bool broken;
                try { broken = !listener.Server.IsBound; } catch (Exception) { broken = true; }
                if (++failures >= 5 || broken)
                {
                    RestartListener(listener);
                    return;
                }
                try { await Task.Delay(200, _stop.Token); } catch (OperationCanceledException) { return; }
                continue;
            }
            catch (Exception)
            {
                return;
            }
            _ = Task.Run(() => HandleIncomingAsync(new FrameChannel(client)));
        }
    }

    /// <summary>Czy nasłuch działa; jeśli nie — uruchamia go ponownie (wołane co kilka sekund i po wybudzeniu).</summary>
    public bool EnsureListening()
    {
        var current = _listener;
        if (current == null || _stop.IsCancellationRequested) return false;
        bool ok;
        try { ok = current.Server.IsBound && current.Server.LocalEndPoint != null; }
        catch (ObjectDisposedException) { ok = false; }
        if (!ok) RestartListener(current);
        return ok;
    }

    /// <summary>Test: nasłuch „pada” jak po zmianie sieci.</summary>
    public void BreakListenerForTests() => _listener?.Stop();

    private int _restarting;

    private void RestartListener(TcpListener old)
    {
        if (Interlocked.Exchange(ref _restarting, 1) == 1) return;
        Log?.Invoke($"Nasłuch na porcie {Port} nie działa — ponowne uruchomienie");
        _ = Task.Run(async () =>
        {
            try
            {
                for (int attempt = 0; !_stop.IsCancellationRequested && ReferenceEquals(_listener, old); attempt++)
                {
                    try { old.Stop(); } catch (Exception) { }
                    try
                    {
                        var fresh = new TcpListener(IPAddress.IPv6Any, Port);
                        fresh.Server.DualMode = true;
                        fresh.Start();
                        _listener = fresh;
                        _ = AcceptLoopAsync(fresh);
                        return;
                    }
                    catch (SocketException)
                    {
                        // Port chwilowo zajęty / brak sieci — próbujemy dalej (port zostaje ten sam, jest w rozgłoszeniach).
                        try { await Task.Delay(attempt == 0 ? 500 : 5000, _stop.Token); } catch (OperationCanceledException) { return; }
                    }
                }
            }
            finally
            {
                Interlocked.Exchange(ref _restarting, 0);
            }
        });
    }

    private bool BeginPairing() => Interlocked.CompareExchange(ref _pairing, 1, 0) == 0;
    private void EndPairing() => Interlocked.Exchange(ref _pairing, 0);

    private async Task HandleIncomingAsync(FrameChannel channel)
    {
        // Rezerwacje z uzgadniania zwalniane zawsze — także gdy uzgadnianie przerwie się po rezerwacji
        // (zła wiadomość, zerwana sieć). Inaczej parowanie / dołączanie do grup zostawało „zajęte” do restartu.
        bool reservedPairing = false, reservedGroup = false;
        using (channel)
        {
            try
            {
                channel.SetTimeout(TimeSpan.FromSeconds(10));
                var session = await Handshake.ServerAsync(channel, Identity, Store.KeyFor,
                    () => reservedPairing = BeginPairing(), () => GuestAllowed?.Invoke() == true,
                    id =>
                    {
                        var refusal = ReserveGroupJoin(id);
                        reservedGroup = refusal == null;
                        return refusal;
                    });
                if (session.Mode == PairMode.Group)
                {
                    await RunGroupJoinAsync(session, session.Peer.Group ?? "", null, channel.RemoteHost, null);
                }
                else if (session.Mode == PairMode.Pair)
                {
                    await RunPairingAsync(session, channel.RemoteHost, null, incoming: true);
                }
                else if (session.Mode == PairMode.Guest)
                {
                    // Gość: tylko pliki, pod nazwą „… (gość)”, bez zapisywania urządzenia.
                    await ServeAsync(session, new PairedPeer(session.Peer.Id, $"{session.Peer.Name} (gość)", session.Peer.Platform, []));
                }
                else
                {
                    Store.Touch(session.Peer.Id, session.Peer.Name, channel.RemoteHost, null);
                    // Adres, z którego ten komputer się łączy, też jest kandydatem (port — ten, na którym zwykle słucha).
                    if (channel.RemoteHost is { } remote)
                        Addresses.Note(session.Peer.Id, remote, Store.Get(session.Peer.Id)?.LastPort ?? DefaultPort, PeerAddresses.Source.Incoming);
                    if (!host.AllowsSessionFrom(session.Peer.Id))
                    {
                        await RefusePausedAsync(session);
                        return;
                    }
                    Track(channel, session.Peer.Id, true);
                    try { await ServeAsync(session); }
                    finally { Track(channel, session.Peer.Id, false); }
                }
            }
            catch (Exception)
            {
                // Pojedyncze nieudane połączenie nie wymaga komunikatu.
            }
            finally
            {
                if (reservedPairing) EndPairing();
                if (reservedGroup) ReleaseGroupJoin();
            }
        }
    }

    /// <summary>Obsługa sparowanego połączenia: schowek, pliki, rozszerzenia (PROTOCOL 4, 6).</summary>
    /// <summary>Tryb gościa włączony (PROTOCOL 7.4): niesparowane urządzenia mogą przysłać pliki.</summary>
    public Func<bool>? GuestAllowed { get; set; }

    private static readonly HashSet<string> GuestMessages = ["files", "file", "file-end", "bye"];

    /// <summary>Pliki przeciągnięte przez krawędź dotarły (id paczki, ścieżki najwyższego poziomu w folderze tymczasowym).</summary>
    public event Action<string, IReadOnlyList<string>>? DragReceived;

    public static string DragRoot { get; } = Path.Combine(Path.GetTempPath(), "Ferry-drag");

    /// <summary>Folder tymczasowy paczki przeciąganej; null, gdy id nie jest bezpieczne (tylko litery, cyfry, „-”).</summary>
    public static string? DragFolder(string? batch) =>
        batch is { Length: > 0 and <= 64 } && batch.All(c => char.IsAsciiLetterOrDigit(c) || c == '-') ? Path.Combine(DragRoot, batch) : null;

    private async Task ServeAsync(Session session, PairedPeer? guest = null)
    {
        var peer = guest ?? Store.Get(session.Peer.Id) ?? throw new FerryException(FerryError.NotPaired);
        var channel = session.Channel;
        FileReceiver? receiver = null;
        string? batch = null;
        ImageReceiver? image = null;
        string? drag = null;
        // Paczka to pliki ze schowka (PROTOCOL 7.7), nie przeciąganie.
        bool clipboardFiles = false;
        // Błąd zapisu w potoku (PROTOCOL 7.8): nadawca jeszcze wysyła — dane pomijamy, na każde „file-end” odpowiadamy tym błędem.
        string? pipelineFailure = null;
        var lastIncomingReport = DateTime.MinValue;
        try
        {
            while (true)
            {
                channel.Frames.SetTimeout(TimeSpan.FromSeconds(30));
                var incoming = await channel.ReceiveAsync();
                if (incoming.Chunk is { } chunk)
                {
                    if (pipelineFailure != null) continue;
                    if (image != null) image.Append(chunk);
                    else if (receiver != null)
                    {
                        receiver.Append(chunk);
                        // Postęp także w trakcie dużego pliku (wcześniej tylko po każdym pliku — pasek skakał z 0 na 100%).
                        if (drag == null && DateTime.UtcNow - lastIncomingReport > TimeSpan.FromMilliseconds(200))
                        {
                            lastIncomingReport = DateTime.UtcNow;
                            Report(peer, new TransferUpdate(receiver.TransferId, peer.Name, true, TransferPhase.Progress, Bytes: receiver.TotalBytes));
                        }
                    }
                    else throw new FerryException(FerryError.Protocol, "dane bez pliku");
                    continue;
                }
                var message = incoming.Message!;
                if (guest != null && !GuestMessages.Contains(incoming.Type ?? ""))
                {
                    await channel.SendAsync(Error("not-paired"));
                    return;
                }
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
                        var content = ClipboardContent.FromMessage(text, message, session.Has(Caps.ClipRich));
                        await channel.SendAsync(host.ReceivedClipboard(content, peer) ? Ok() : Error("disabled"));
                        break;
                    }
                    case "clip-image":
                    {
                        var size = Long(message, "size");
                        if (size < 0 || size > MaxImageBytes)
                        {
                            await channel.SendAsync(Error("too-big"));
                            throw new FerryException(FerryError.Protocol, "clip-image");
                        }
                        image = new ImageReceiver(size);
                        break;
                    }
                    case "clip-image-end":
                    {
                        var hash = Str(message, "sha256");
                        if (image == null || hash == null) throw new FerryException(FerryError.Protocol, "clip-image-end");
                        var png = image.Finish(hash);
                        image = null;
                        if (png == null) { await channel.SendAsync(Error("checksum")); break; }
                        await channel.SendAsync(host.ReceivedClipboard(ClipboardContent.FromImage(png), peer) ? Ok() : Error("disabled"));
                        break;
                    }
                    case "files":
                    {
                        // Pliki ze schowka (PROTOCOL 7.7): zależą od wspólnego schowka, nie od „Odbieraj pliki”, i bez pytania.
                        var clipFolder = guest == null && session.Has(Caps.ClipFiles) ? DragFolder(Str(message, "clip")) : null;
                        bool accepts = clipFolder != null ? host.AcceptsClipboardFiles : guest != null || host.AcceptsFiles;
                        if (!accepts)
                        {
                            await channel.SendAsync(Error("disabled"));
                            break;
                        }
                        // Przeciąganie przez krawędź robi sam użytkownik — bez pytania; reszta może czekać na „Akceptuj” (PROTOCOL 8.1).
                        if (clipFolder == null && !(guest == null && session.Has(Caps.KvmDrag) && DragFolder(Str(message, "drag")) != null))
                        {
                            int count = Int(message, "count");
                            long bytes = Math.Max(0, Long(message, "bytes"));
                            var approved = await WaitForDecisionAsync(session, ApprovalTimeout, t => host.ApproveFilesAsync(count, bytes, peer, t));
                            if (!approved)
                            {
                                await channel.SendAsync(Error("declined"));
                                break;
                            }
                        }
                        if (batch != null && receiver != null) RememberBatch(batch, receiver.TopLevel);
                        receiver?.Dispose();
                        batch = session.Has(Caps.Resume) ? Str(message, "batch") : null;
                        // Przeciąganie przez krawędź (PROTOCOL 7.5): pliki do folderu tymczasowego, potem upuszczenie pod kursorem.
                        drag = guest == null && session.Has(Caps.KvmDrag) && DragFolder(Str(message, "drag")) is { } dragFolder ? dragFolder : null;
                        clipboardFiles = clipFolder != null;
                        if (clipFolder != null) drag = clipFolder;
                        pipelineFailure = null;
                        receiver = new FileReceiver(drag ?? Downloads, Guid.NewGuid(), peer.Name, batch != null ? RecallBatch(batch) : null);
                        // Przesyłka w grupie, do której oboje należymy (PROTOCOL 9.6) — tylko znacznik w historii.
                        if (guest == null && Str(message, "group")?.ToLowerInvariant() is { } inGroup && Groups?.Get(inGroup) != null)
                            TagTransfer(receiver.TransferId, inGroup);
                        await channel.SendAsync(Ok());
                        if (drag == null) Report(peer, new TransferUpdate(receiver.TransferId, peer.Name, true, TransferPhase.Started,
                            Int(message, "count"), Long(message, "bytes")));
                        break;
                    }
                    case "file" when pipelineFailure != null:
                        break;
                    case "file-end" when pipelineFailure != null:
                        await channel.SendAsync(Error(pipelineFailure));
                        break;
                    case "file":
                    {
                        var name = Str(message, "name");
                        var size = Long(message, "size");
                        if (receiver == null || name == null || size < 0) throw new FerryException(FerryError.Protocol, "file");
                        // Mały plik w potoku (PROTOCOL 7.8): bez „offset” — od zera, odpowiedź dopiero po „file-end”.
                        bool nowait = session.Has(Caps.Pipeline) && message["nowait"] is JsonValue nw && nw.TryGetValue<bool>(out var flag) && flag;
                        if (nowait)
                        {
                            try
                            {
                                receiver.Begin(name, size);
                            }
                            catch (FileReceiver.Failure failure)
                            {
                                // Odpowiedź dopiero na „file-end” (nadawca nie czeka) — do tego czasu pomijamy dane.
                                pipelineFailure = failure.Code;
                                if (drag == null && failure.Code == "io")
                                    Report(peer, new TransferUpdate(receiver.TransferId, peer.Name, true, TransferPhase.Failed,
                                        Error: FerryException.DescribeCode(failure.Code)));
                            }
                        }
                        else if (session.Has(Caps.Resume))
                        {
                            long offset;
                            try
                            {
                                offset = receiver.Begin(name, size, Str(message, "key"));
                            }
                            catch (FileReceiver.Failure failure)
                            {
                                await channel.SendAsync(Error(failure.Code));
                                throw new FerryException(FerryError.Remote, failure.Code);
                            }
                            await channel.SendAsync(new JsonObject { ["t"] = "offset", ["bytes"] = offset });
                        }
                        else
                        {
                            receiver.Begin(name, size);
                        }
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
                            if (drag == null) Report(peer, new TransferUpdate(receiver.TransferId, peer.Name, true, TransferPhase.Progress, Bytes: receiver.TotalBytes));
                        }
                        catch (FileReceiver.Failure failure)
                        {
                            await channel.SendAsync(Error(failure.Code));
                            Report(peer, new TransferUpdate(receiver.TransferId, peer.Name, true, TransferPhase.Failed,
                                Error: FerryException.DescribeCode(failure.Code)));
                        }
                        break;
                    }
                    case "bye":
                        if (clipboardFiles && receiver is { Saved.Count: > 0 })
                            ClipboardFilesReceived?.Invoke(receiver.Saved.ToList(), peer);
                        else if (drag != null && receiver is { Saved.Count: > 0 })
                            DragReceived?.Invoke(Path.GetFileName(drag), receiver.Saved.ToList());
                        else if (receiver is { Saved.Count: > 0 })
                            Report(peer, new TransferUpdate(receiver.TransferId, peer.Name, true, TransferPhase.Finished,
                                Bytes: receiver.TotalBytes, Paths: receiver.Saved.ToList()));
                        return;
                    case "pause" or "resume" when guest == null:
                        host.PeerPaused(peer.Id, incoming.Type == "pause", Str(message, "reason"));
                        await channel.SendAsync(Ok());
                        break;
                    case { } type:
                        // Rozszerzenia (sync, ekran, wspólna mysz) — w osobnych plikach; true = rozmowa zakończona.
                        if (await ServeExtensionAsync(type, message, session, peer)) return;
                        break;
                    default:
                        throw new FerryException(FerryError.Protocol, "nieznana wiadomość");
                }
            }
        }
        finally
        {
            if (batch != null && receiver != null) RememberBatch(batch, receiver.TopLevel);
            receiver?.Dispose();
        }
    }

    // ------------------------------------------------------------------ paczki (wznawianie)

    private readonly Dictionary<string, (DateTime Date, Dictionary<string, string> TopLevel)> _batches = new();

    private void RememberBatch(string id, Dictionary<string, string> topLevel)
    {
        lock (_batches)
        {
            foreach (var old in _batches.Where(b => DateTime.UtcNow - b.Value.Date > FileReceiver.PartialLifetime).Select(b => b.Key).ToList())
                _batches.Remove(old);
            _batches[id] = (DateTime.UtcNow, new Dictionary<string, string>(topLevel));
        }
    }

    private Dictionary<string, string>? RecallBatch(string id)
    {
        lock (_batches) return _batches.TryGetValue(id, out var b) ? new Dictionary<string, string>(b.TopLevel) : null;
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

    /// <summary>Dziennik diagnostyczny (Windows: %APPDATA%\Ferry\ferry.log) — etapy i przyczyny awarii, bez adresów i treści.</summary>
    public static Action<string>? Log { get; set; }

    /// <summary>Znane adresy sparowanych komputerów (odzyskiwanie łączności po zmianie IP).</summary>
    public PeerAddresses Addresses { get; } = new();

    /// <summary>Połączenie z odzyskiwaniem adresu: gdy pod wskazanym adresem nie da się połączyć, próbujemy innych znanych
    /// (rozgłoszenia z kilku interfejsów, udane i przychodzące połączenia, ręczny, ostatni). Ponawiamy tylko nieudane
    /// nawiązanie połączenia (nic jeszcze nie zostało wysłane), a uzgadnianie z kluczem parowania potwierdza, że to
    /// właściwy komputer.</summary>
    private async Task<Session> OpenSessionAsync(PairedPeer peer, string remoteHost, int port)
    {
        if (peer.Key.Length == 0) return await ConnectSessionAsync(peer, remoteHost, port, TimeSpan.FromSeconds(5));
        var stored = Store.Get(peer.Id);
        var candidates = Addresses.Candidates(peer.Id, new PeerAddresses.Address(remoteHost, port),
            stored?.ManualHost is { } mh ? new PeerAddresses.Address(mh, stored.ManualPort ?? DefaultPort) : null,
            stored?.LastHost is { } lh ? new PeerAddresses.Address(lh, stored.LastPort ?? DefaultPort) : null);
        Exception? first = null;
        var unknownSeen = false;
        for (int i = 0; i < candidates.Count; i++)
        {
            var address = candidates[i];
            try
            {
                Session session;
                try
                {
                    session = await ConnectSessionAsync(peer, address.Host, address.Port, TimeSpan.FromSeconds(i == 0 ? 5 : 3));
                }
                catch (FerryException e) when (i == 0 && e.Error == FerryError.UnknownDevice)
                {
                    // Tuż po sparowaniu druga strona mogła jeszcze nie zapisać klucza — jedno ponowienie po chwili.
                    await Task.Delay(300);
                    session = await ConnectSessionAsync(peer, address.Host, address.Port, TimeSpan.FromSeconds(5));
                }
                Addresses.Note(peer.Id, address.Host, address.Port, PeerAddresses.Source.Success);
                return session;
            }
            catch (FerryException e) when (e.Error == FerryError.Remote && e.Code != "unknown-device")
            {
                // Właściwy komputer odpowiedział sensownym błędem — inne adresy nic nie zmienią.
                throw;
            }
            catch (Exception e)
            {
                if (e is FerryException { Error: FerryError.UnknownDevice }) unknownSeen = true;
                var reason = ConnectDiagnostics.Take(address.Host, address.Port);
                Addresses.NoteFailure(peer.Id, address.Host, address.Port, reason);
                // Dziennik bez adresu i treści: urządzenie (4 znaki id), etap, przyczyna.
                Log?.Invoke($"Połączenie z {peer.Id[..Math.Min(4, peer.Id.Length)]}: {(reason == null ? "uzgadnianie" : "nawiązanie")} nieudane ({reason?.ToString() ?? e.GetType().Name})");
                first ??= e;
            }
        }
        Log?.Invoke($"Połączenie z {peer.Id[..Math.Min(4, peer.Id.Length)]}: żaden z {candidates.Count} adresów nie zadziałał");
        Addresses.NoteAllFailed(peer.Id);
        // Pod którymś adresem odpowiedziało Ferry, które nas nie zna → to sprawa parowania, nie sieci.
        if (unknownSeen) throw new FerryException(FerryError.UnknownDevice);
        throw first ?? new FerryException(FerryError.Unreachable);
    }

    private async Task<Session> ConnectSessionAsync(PairedPeer peer, string remoteHost, int port, TimeSpan timeout)
    {
        var channel = await FrameChannel.ConnectAsync(remoteHost, port, timeout);
        channel.SetTimeout(TimeSpan.FromSeconds(10));
        try
        {
            // Pusty klucz = wysyłka jako gość (PROTOCOL 7.4) — bez parowania.
            var session = peer.Key.Length == 0 ? await Handshake.ClientGuestAsync(channel, Identity) : await Handshake.ClientAsync(channel, Identity, peer.Key);
            if (session.Peer.Id != peer.Id) throw new FerryException(FerryError.UnknownDevice);
            if (peer.Key.Length > 0) Store.Touch(peer.Id, session.Peer.Name, remoteHost, port);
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

    /// <summary>Sprawdza, które sparowane urządzenie odpowiada pod adresem (połączenie + auth + bye).
    /// null = pod adresem nikt nie słucha albo to urządzenie niesparowane. Służy też jako „ping” (np. przez Tailscale).</summary>
    public async Task<PairedPeer?> IdentifyAsync(string remoteHost, int port, TimeSpan? timeout = null)
    {
        FrameChannel channel;
        try { channel = await FrameChannel.ConnectAsync(remoteHost, port, timeout ?? TimeSpan.FromSeconds(3)); }
        catch (FerryException) { return null; }
        using (channel)
        {
            try
            {
                channel.SetTimeout(timeout ?? TimeSpan.FromSeconds(5));
                var session = await Handshake.ClientAnyAsync(channel, Identity, Store.KeyFor);
                try { await session.Channel.SendAsync(new JsonObject { ["t"] = "bye" }); } catch (FerryException) { }
                Store.Touch(session.Peer.Id, session.Peer.Name, remoteHost, port);
                Addresses.Note(session.Peer.Id, remoteHost, port, PeerAddresses.Source.Success);
                return Store.Get(session.Peer.Id);
            }
            catch (Exception)
            {
                return null;
            }
        }
    }

    public Task SendClipboardAsync(string text, PairedPeer peer, string remoteHost, int port) =>
        SendClipboardAsync(ClipboardContent.FromText(text), peer, remoteHost, port);

    /// <summary>Tekst albo obrazek (PNG). Obrazek tylko, gdy druga strona zna clip-image — inaczej błąd „unsupported”.</summary>
    public async Task SendClipboardAsync(ClipboardContent content, PairedPeer peer, string remoteHost, int port)
    {
        var session = await OpenSessionAsync(peer, remoteHost, port);
        using var channel = session.Channel;
        channel.Frames.SetTimeout(TimeSpan.FromSeconds(30));
        if (content.Png is { } png)
        {
            if (!session.Has(Caps.ClipImage)) throw new FerryException(FerryError.Remote, "unsupported");
            if (png.LongLength > MaxImageBytes) throw new FerryException(FerryError.Remote, "too-big");
            await channel.SendAsync(new JsonObject { ["t"] = "clip-image", ["format"] = "png", ["size"] = png.Length });
            for (int offset = 0; offset < png.Length; offset += ChunkSize)
                await channel.SendChunkAsync(png.AsSpan(offset, Math.Min(ChunkSize, png.Length - offset)));
            await channel.SendAsync(new JsonObject { ["t"] = "clip-image-end", ["sha256"] = FerryCrypto.Hex(SHA256.HashData(png)) });
        }
        else
        {
            await channel.SendAsync(ClipMessage(content with { Text = content.Text ?? "" }, session.Has(Caps.ClipRich)));
        }
        await channel.ExpectAsync("ok");
        try { await channel.SendAsync(new JsonObject { ["t"] = "bye" }); } catch (FerryException) { }
    }

    private static bool IsTransient(FerryException e) => e.Error is FerryError.ConnectionClosed or FerryError.Unreachable or FerryError.Timeout;

    /// <summary>Wysyła pliki i foldery (rekurencyjnie, ze ścieżkami względnymi). Po zerwaniu ponawia i wznawia.</summary>
    /// <param name="dragBatch">Przeciąganie przez krawędź (PROTOCOL 7.5): odbiorca upuści pliki pod kursorem zamiast do Pobranych.</param>
    /// <param name="group">Wysyłka do grupy (PROTOCOL 9.6): pole „group” w „files” — odbiorca oznacza ją w historii.</param>
    /// <param name="clipBatch">Pliki skopiowane do schowka (PROTOCOL 7.7): tylko do strony z clip-files (inaczej „unsupported”), bez listy przesyłania.</param>
    public async Task SendFilesAsync(IEnumerable<string> paths, PairedPeer peer, string remoteHost, int port, Guid? transferId = null, string? dragBatch = null,
        string? group = null, string? clipBatch = null)
    {
        var chosen = paths.ToList();
        var items = FileSender.Collect(chosen);
        if (items.Count == 0) return;
        var id = transferId ?? Guid.NewGuid();
        if (group != null) TagTransfer(id, group);
        long total = items.Sum(i => i.Size);
        var batch = Guid.NewGuid().ToString().ToLowerInvariant();
        bool quiet = clipBatch != null;
        void Tell(TransferUpdate update) { if (!quiet) Report(peer, update); }
        Tell(new TransferUpdate(id, peer.Name, false, TransferPhase.Started, items.Count, total, chosen));
        int done = 0;
        for (int attempt = 0; ; attempt++)
        {
            try
            {
                long confirmedBytes = items.Take(done).Sum(i => i.Size);
                await SendBatchAsync(items.Skip(done).ToList(), batch, confirmedBytes, peer, remoteHost, port, id, () => done++, dragBatch, group, clipBatch);
                Tell(new TransferUpdate(id, peer.Name, false, TransferPhase.Finished, items.Count, total, chosen));
                return;
            }
            catch (FerryException e) when (IsTransient(e) && attempt < RetryDelays.Length)
            {
                Tell(new TransferUpdate(id, peer.Name, false, TransferPhase.Retrying, Files: attempt + 1));
                await Task.Delay(RetryDelays[attempt]);
            }
            catch (Exception e)
            {
                Tell(new TransferUpdate(id, peer.Name, false, TransferPhase.Failed, Error: e.Message));
                throw;
            }
        }
    }

    private async Task SendBatchAsync(List<FileSender.Item> items, string batch, long alreadySent, PairedPeer peer, string remoteHost, int port,
        Guid id, Action confirmed, string? dragBatch = null, string? group = null, string? clipBatch = null)
    {
        var session = await OpenSessionAsync(peer, remoteHost, port);
        using var channel = session.Channel;
        var resume = session.Has(Caps.Resume);
        channel.Frames.SetTimeout(TimeSpan.FromSeconds(30));
        var announce = new JsonObject { ["t"] = "files", ["count"] = items.Count, ["bytes"] = items.Sum(i => i.Size) };
        if (resume) announce["batch"] = batch;
        if (dragBatch != null && session.Has(Caps.KvmDrag)) announce["drag"] = dragBatch;
        if (group != null && session.Has(Caps.Group)) announce["group"] = group;
        if (clipBatch != null)
        {
            if (!session.Has(Caps.ClipFiles)) throw new FerryException(FerryError.Remote, "unsupported");
            announce["clip"] = clipBatch;
        }
        await channel.SendAsync(announce);
        // Odbiorca może czekać na „Akceptuj” — z „wait” do 2 minut (PROTOCOL 8.1, 8.4).
        await channel.ExpectReplyAsync("ok", ReplyTimeout);
        long sent = alreadySent;
        var lastReport = DateTime.MinValue;
        var buffer = new byte[ChunkSize];
        var pipeline = session.Has(Caps.Pipeline);
        // Pliki z potoku, na których „ok” jeszcze czekamy (odpowiedzi przychodzą po kolei).
        int pending = 0;
        async Task DrainAsync()
        {
            channel.Frames.SetTimeout(TimeSpan.FromSeconds(60));
            for (; pending > 0; pending--)
            {
                await channel.ExpectAsync("ok");
                confirmed();
            }
        }
        foreach (var item in items)
        {
            bool pipelined = pipeline && item.Size <= PipelineMaxSize;
            // Duży plik czeka na „offset” — najpierw odbieramy zaległe „ok”, żeby odpowiedzi się nie pomieszały.
            if (!pipelined) await DrainAsync();
            var header = new JsonObject { ["t"] = "file", ["name"] = item.RelativePath, ["size"] = item.Size };
            if (resume) header["key"] = item.ResumeKey(Identity.Id);
            if (pipelined) header["nowait"] = true;
            await channel.SendAsync(header);
            long skip = 0;
            if (resume && !pipelined) skip = Math.Clamp(Long(await channel.ExpectAsync("offset"), "bytes"), 0, item.Size);
            using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            await using (var stream = new FileStream(item.Path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 1 << 16, true))
            {
                // Część, którą odbiorca już ma: tylko do sumy kontrolnej.
                long toSkip = skip;
                while (toSkip > 0)
                {
                    int read = await stream.ReadAsync(buffer.AsMemory(0, (int)Math.Min(ChunkSize, toSkip)));
                    if (read == 0) throw new FerryException(FerryError.Protocol, "plik się zmienił w trakcie wysyłania");
                    hash.AppendData(buffer, 0, read);
                    toSkip -= read;
                }
                sent += skip;
                long remaining = item.Size - skip;
                while (remaining > 0)
                {
                    int read = await stream.ReadAsync(buffer.AsMemory(0, (int)Math.Min(ChunkSize, remaining)));
                    if (read == 0) throw new FerryException(FerryError.Protocol, "plik się zmienił w trakcie wysyłania");
                    hash.AppendData(buffer, 0, read);
                    channel.Frames.SetTimeout(TimeSpan.FromSeconds(30));
                    await channel.SendChunkAsync(buffer.AsSpan(0, read));
                    remaining -= read;
                    sent += read;
                    TestBytesOnWire += read;
                    if (TestDropAfterBytes is { } limit && TestBytesOnWire >= limit)
                    {
                        TestDropAfterBytes = null;
                        channel.Frames.Dispose();
                    }
                    if (clipBatch == null && DateTime.UtcNow - lastReport > TimeSpan.FromMilliseconds(150))
                    {
                        lastReport = DateTime.UtcNow;
                        Report(peer, new TransferUpdate(id, peer.Name, false, TransferPhase.Progress, Bytes: sent));
                    }
                }
            }
            await channel.SendAsync(new JsonObject { ["t"] = "file-end", ["sha256"] = FerryCrypto.Hex(hash.GetHashAndReset()) });
            if (pipelined)
            {
                if (++pending >= PipelineWindow) await DrainAsync();
            }
            else
            {
                channel.Frames.SetTimeout(TimeSpan.FromSeconds(60));
                await channel.ExpectAsync("ok");
                confirmed();
            }
        }
        await DrainAsync();
        try { await channel.SendAsync(new JsonObject { ["t"] = "bye" }); } catch (FerryException) { }
    }

    // ------------------------------------------------------------------ pomocnicze

    private readonly Dictionary<Guid, string> _transferGroups = new();

    private void TagTransfer(Guid id, string group)
    {
        lock (_transferGroups) _transferGroups[id] = group;
    }

    private void Report(PairedPeer peer, TransferUpdate update)
    {
        string? group;
        lock (_transferGroups) group = _transferGroups.GetValueOrDefault(update.Id);
        host.Transfer(update with { PeerId = peer.Id, GroupId = group });
    }

    internal static JsonObject Ok() => new() { ["t"] = "ok" };
    internal static JsonObject Error(string code) => new() { ["t"] = "error", ["code"] = code };

    public static string? Str(JsonObject json, string key) =>
        json[key] is JsonValue v && v.TryGetValue<string>(out var s) ? s : null;

    public static long Long(JsonObject json, string key)
    {
        if (json[key] is not JsonValue v) return -1;
        if (v.TryGetValue<long>(out var l)) return l;
        if (v.TryGetValue<double>(out var d)) return (long)d;
        return -1;
    }

    /// <summary>Liczba z JSON niezależnie od tego, czy zapisano ją jako całkowitą, czy ułamkową.</summary>
    public static double? Double(JsonObject json, string key)
    {
        if (json[key] is not JsonValue v) return null;
        if (v.TryGetValue<double>(out var d)) return d;
        if (v.TryGetValue<long>(out var l)) return l;
        if (v.TryGetValue<int>(out var i)) return i;
        return null;
    }

    internal static int Int(JsonObject json, string key) => (int)Math.Clamp(Long(json, key), 0, int.MaxValue);

    public void Dispose()
    {
        _stop.Cancel();
        _listener?.Stop();
    }
}
