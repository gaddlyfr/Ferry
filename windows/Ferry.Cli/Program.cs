using System.Text.Json;
using Ferry.Core;

// ferry-cli — Ferry w konsoli (diagnostyka i testy zgodności z wersją na Maca).
//   ferry-cli [--data <folder>] [--name <nazwa>] [--yes] <polecenie>
//   serve [port]                    nasłuchuje (parowanie, schowek, pliki → <data>/dl)
//   devices [sekundy]               pokazuje urządzenia słyszane w sieci
//   pair <host> [port]              paruje
//   clip <host> <port> <id> <tekst> wysyła tekst do sparowanego urządzenia
//   send <host> <port> <id> <pliki…> wysyła pliki/foldery
//   sync <host> <port> <id> <folder> jedna runda synchronizacji (prowadzi ten komputer)
//   peers                           sparowane urządzenia
//   serve --sync <folder>           zgoda na synchronizację z każdym sparowanym
//   serve --guest --status --clip <tekst>   tryb gościa, udostępnianie stanu, schowek do pobrania (1.4)
//   status|clip-get|displays <host> <port> <id>     rozszerzenia 1.4 (PROTOCOL 7)
//   guest-send <host> <port> <id> <pliki…>          wysyłka jako gość (bez parowania)
//   kvm-drag <host> <port> <id> <pliki…>            przeciąganie plików przez krawędź we wspólnej myszy

var argsList = args.ToList();
string Option(string name, string fallback)
{
    int i = argsList.IndexOf(name);
    if (i < 0 || i + 1 >= argsList.Count) return fallback;
    var value = argsList[i + 1];
    argsList.RemoveRange(i, 2);
    return value;
}
bool Flag(string name) => argsList.Remove(name);

var data = Option("--data", Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".ferry-cli"));
var name = Option("--name", Environment.MachineName + " (cli)");
var yes = Flag("--yes");
var syncDir = Option("--sync", "");
var screenTest = Flag("--screen-test");
var h264 = Option("--h264", ""); // nagrany strumień H.264 (testvectors/screen-h264.bin) — ekran testowy nadaje H.264
var h264Dump = Option("--h264-dump", ""); // screen: zapisz odebrane klatki H.264 (do sprawdzenia dekoderem na Macu)
var guestMode = Flag("--guest");
var shareStatus = Flag("--status");
var clipText = Option("--clip", "");
Directory.CreateDirectory(data);

var idFile = Path.Combine(data, "id.txt");
if (!File.Exists(idFile)) File.WriteAllText(idFile, Guid.NewGuid().ToString().ToLowerInvariant());
var identity = new LocalIdentity(File.ReadAllText(idFile).Trim(), name, "windows")
{
    Caps = h264.Length > 0 || h264Dump.Length > 0 ? Caps.All.Append(Caps.H264).ToHashSet() : Caps.All,
};
var store = new PeerStore(data);
var host = new ConsoleHost(yes)
{
    Sync = syncDir.Length > 0 ? new SyncFolder(syncDir) : null, ScreenTest = screenTest,
    Recorded = h264.Length > 0 ? RecordedH264.Load(h264) : null,
};
using var node = new FerryNode(identity, store, Path.Combine(data, "dl"), host);
if (guestMode) node.GuestAllowed = () => true;
if (shareStatus) node.StatusProvider = () => new PeerStatus(0.5, false, 0.25, 0.5, 100, 1000, 3600);
if (clipText.Length > 0) node.ClipboardProvider = () => ClipboardContent.FromText(clipText);
node.DragReceived += (batch, paths) => Console.WriteLine($"DRAGGED {batch} {string.Join("|", paths.Select(Path.GetFileName))}");

if (argsList.Count == 0)
{
    Console.WriteLine("Użycie: ferry-cli [--data dir] [--name nazwa] [--yes] serve|devices|pair|clip|send|peers …");
    return 2;
}

try
{
    switch (argsList[0])
    {
        case "serve":
        {
            node.Start(argsList.Count > 1 ? int.Parse(argsList[1]) : FerryNode.DefaultPort);
            using var discovery = new Discovery(identity, node.Port, b => { }) { Guest = () => guestMode };
            if (!argsList.Contains("--no-discovery")) discovery.Start();
            Console.WriteLine($"READY {node.Port} {identity.Id}");
            await Task.Delay(Timeout.Infinite);
            return 0;
        }
        case "devices":
        {
            var seen = new Dictionary<string, Beacon>();
            using var discovery = new Discovery(identity, 0, b => { lock (seen) seen[b.Id] = b; });
            discovery.Start();
            await Task.Delay(TimeSpan.FromSeconds(argsList.Count > 1 ? double.Parse(argsList[1]) : 6));
            lock (seen)
                foreach (var b in seen.Values) Console.WriteLine($"{b.Id}\t{b.Name}\t{b.Platform}\t{b.Host}:{b.Port}");
            return 0;
        }
        case "pair":
        {
            var peer = await node.PairAsync(argsList[1], argsList.Count > 2 ? int.Parse(argsList[2]) : FerryNode.DefaultPort);
            Console.WriteLine($"PAIRED {peer.Id} {peer.Name} {peer.Platform}");
            return 0;
        }
        case "clip":
        {
            var peer = store.Get(argsList[3]) ?? throw new FerryException(FerryError.NotPaired);
            await node.SendClipboardAsync(argsList[4], peer, argsList[1], int.Parse(argsList[2]));
            Console.WriteLine("CLIP OK");
            return 0;
        }
        case "send":
        {
            var peer = store.Get(argsList[3]) ?? throw new FerryException(FerryError.NotPaired);
            await node.SendFilesAsync(argsList.Skip(4), peer, argsList[1], int.Parse(argsList[2]));
            Console.WriteLine("SEND OK");
            return 0;
        }
        case "sync":
        {
            // sync <host> <port> <id> <folder> — jedna runda (ten komputer prowadzi), baza w <data>/sync-<id>.json
            var peer = store.Get(argsList[3]) ?? throw new FerryException(FerryError.NotPaired);
            var baseFile = Path.Combine(data, $"sync-{peer.Id}.json");
            var @base = File.Exists(baseFile) ? JsonSerializer.Deserialize<Dictionary<string, string>>(File.ReadAllText(baseFile))! : new();
            var (newBase, report) = await node.SyncRoundAsync(peer, argsList[1], int.Parse(argsList[2]), new SyncFolder(argsList[4]), @base);
            File.WriteAllText(baseFile, JsonSerializer.Serialize(newBase));
            Console.WriteLine($"SYNC OK pulled={report.Pulled} pushed={report.Pushed} deleted={report.Deleted} conflicts={report.Conflicts}");
            return 0;
        }
        case "screen":
        {
            // screen <host> <port> <id> <klatki> — podgląd ze sterowaniem: odbiera klatki, wysyła ruch i klawisz
            var peer = store.Get(argsList[3]) ?? throw new FerryException(FerryError.NotPaired);
            using var screen = await node.OpenScreenAsync(peer, argsList[1], int.Parse(argsList[2]), new ScreenSettings(640, 30, 0.6), control: true,
                codec: h264Dump.Length > 0 ? ScreenCodec.H264 : ScreenCodec.Jpeg);
            Console.WriteLine($"SCREEN {screen.Width}x{screen.Height} control={screen.Control} codec={screen.Codec}");
            await using var dump = h264Dump.Length > 0 ? File.Create(h264Dump) : null;
            int wanted = int.Parse(argsList[4]), got = 0;
            using var done = new CancellationTokenSource();
            var receiving = screen.ReceiveFramesAsync(async frame =>
            {
                Console.WriteLine($"FRAME {frame.Width}x{frame.Height} {frame.Jpeg.Length} {FerryCrypto.Hex(System.Security.Cryptography.SHA256.HashData(frame.Jpeg))[..16]} {frame.Codec} key={frame.IsKey}");
                if (dump != null)
                {
                    dump.WriteByte(frame.IsKey ? (byte)1 : (byte)0);
                    var length = new byte[4];
                    System.Buffers.Binary.BinaryPrimitives.WriteUInt32BigEndian(length, (uint)frame.Jpeg.Length);
                    dump.Write(length);
                    dump.Write(frame.Jpeg);
                }
                if (++got == 1)
                {
                    await screen.SendAsync(InputEvent.Move(0.5, 0.25));
                    await screen.SendAsync(InputEvent.Key("KeyA", true));
                }
                if (got >= wanted) done.Cancel();
            });
            try { await Task.WhenAny(receiving, Task.Delay(Timeout.Infinite, done.Token)); } catch (OperationCanceledException) { }
            Console.WriteLine("SCREEN OK");
            return 0;
        }
        case "kvm":
        {
            // kvm <host> <port> <id> — wjazd przez lewą krawędź, ruch w prawo, potem w lewo aż do wyjazdu
            var peer = store.Get(argsList[3]) ?? throw new FerryException(FerryError.NotPaired);
            using var shared = await node.OpenSharedAsync(peer, argsList[1], int.Parse(argsList[2]), ScreenEdge.Left, 0.4);
            var leave = shared.WaitForLeaveAsync();
            await shared.SendAsync(InputEvent.Rel(30, 0));
            await shared.SendAsync(InputEvent.Key("ShiftLeft", true));
            await shared.SendAsync(InputEvent.Rel(-200, 5));
            var position = await leave;
            Console.WriteLine($"LEAVE {position?.ToString("0.00", System.Globalization.CultureInfo.InvariantCulture) ?? "null"}");
            return 0;
        }
        case "caps":
        {
            // caps <host> <port> <id> — połączenie sparowane tylko po to, żeby odczytać, co druga strona obsługuje
            var peer = store.Get(argsList[3]) ?? throw new FerryException(FerryError.NotPaired);
            using var channel = await FrameChannel.ConnectAsync(argsList[1], int.Parse(argsList[2]));
            channel.SetTimeout(TimeSpan.FromSeconds(10));
            var session = await Handshake.ClientAsync(channel, identity, peer.Key);
            Console.WriteLine($"PEER {session.Peer.Name} {session.Peer.Platform} app={session.Peer.App ?? "?"} caps=[{string.Join(",", session.Peer.Caps.Order())}]");
            try { await session.Channel.SendAsync(new System.Text.Json.Nodes.JsonObject { ["t"] = "bye" }); } catch (FerryException) { }
            return 0;
        }
        case "status":
        {
            var peer = store.Get(argsList[3]) ?? throw new FerryException(FerryError.NotPaired);
            var status = await node.GetStatusAsync(peer, argsList[1], int.Parse(argsList[2]));
            Console.WriteLine($"STATUS {status.ToJson().ToJsonString()}");
            return 0;
        }
        case "clip-get":
        {
            var peer = store.Get(argsList[3]) ?? throw new FerryException(FerryError.NotPaired);
            var content = await node.GetClipboardAsync(peer, argsList[1], int.Parse(argsList[2]));
            Console.WriteLine(content.Png is { } png ? $"CLIPGET image {png.Length}" : $"CLIPGET text {JsonSerializer.Serialize(content.Text)}");
            return 0;
        }
        case "displays":
        {
            var peer = store.Get(argsList[3]) ?? throw new FerryException(FerryError.NotPaired);
            var list = await node.GetDisplaysAsync(peer, argsList[1], int.Parse(argsList[2]));
            Console.WriteLine($"DISPLAYS {string.Join(",", list.Select(d => $"{d.Id}:{d.Width}x{d.Height}:{(d.Main ? "main" : "side")}"))}");
            return 0;
        }
        case "guest-send":
        {
            var guest = GuestPeer.For(argsList[3], "?", "mac");
            await node.SendFilesAsync(argsList.Skip(4), guest, argsList[1], int.Parse(argsList[2]));
            Console.WriteLine("GUEST OK");
            return 0;
        }
        case "kvm-drag":
        {
            // kvm-drag <host> <port> <id> <pliki…> — wjazd przez lewą krawędź z przeciąganymi plikami, potem puszczenie przycisku
            var peer = store.Get(argsList[3]) ?? throw new FerryException(FerryError.NotPaired);
            var (dragHost, dragPort) = (argsList[1], int.Parse(argsList[2]));
            var files = argsList.Skip(4).ToList();
            using var shared = await node.OpenSharedAsync(peer, dragHost, dragPort, ScreenEdge.Left, 0.5);
            var batch = Guid.NewGuid().ToString("N");
            if (shared.CanDrag) await shared.SendDragAsync(batch, files.Select(Path.GetFileName)!);
            await node.SendFilesAsync(files, peer, dragHost, dragPort, dragBatch: shared.CanDrag ? batch : null);
            await shared.SendAsync(InputEvent.Press(0, false));
            Console.WriteLine($"DRAG OK canDrag={shared.CanDrag} batch={batch}");
            return 0;
        }
        case "peers":
            foreach (var p in store.All) Console.WriteLine($"{p.Id}\t{p.Name}\t{p.Platform}\t{p.LastHost}:{p.LastPort}");
            return 0;
        default:
            Console.Error.WriteLine($"Nieznane polecenie: {argsList[0]}");
            return 2;
    }
}
catch (FerryException e)
{
    Console.WriteLine($"ERROR {e.Error} {e.Code} {e.Message}");
    return 1;
}

sealed class ConsoleHost(bool autoAccept) : IFerryHost
{
    public SyncFolder? Sync { get; init; }
    public bool ScreenTest { get; init; }
    public RecordedH264? Recorded { get; init; }
    private TestScreen? _screen;

    public RemoteAccess? RemoteAccessFor(PairedPeer peer)
    {
        if (!ScreenTest) return null;
        _screen ??= new TestScreen(Recorded);
        return new RemoteAccess(true, true, _screen, _screen);
    }
    public void RemoteSession(PairedPeer peer, RemoteKind kind, bool active) => Print($"REMOTE {kind} {active} {peer.Name}");
    public SyncFolder? SyncFolderFor(PairedPeer peer) => Sync;
    public void SyncPoked(PairedPeer peer) => Print($"POKE {peer.Name}");

    private static readonly object Out = new();

    private static void Print(string line)
    {
        lock (Out) Console.WriteLine(line);
    }

    public async Task<bool> ConfirmPairingAsync(Hello peer, string code, bool incoming, CancellationToken cancelled)
    {
        Print($"CODE {code} {peer.Name} {peer.Platform}");
        if (autoAccept) return true;
        Console.Write("Kody takie same? [t/n] ");
        var answer = await Task.Run(Console.ReadLine, cancelled);
        return answer?.Trim().ToLowerInvariant() is "t" or "y" or "tak";
    }

    public void PairingEnded(string peerId) { }
    public void Paired(PairedPeer peer) => Print($"PAIRED {peer.Id} {peer.Name} {peer.Platform}");

    public bool ReceivedClipboard(ClipboardContent content, PairedPeer from)
    {
        Print(content.Png is { } png ? $"CLIPIMAGE {from.Name} {png.Length} {FerryCrypto.Hex(System.Security.Cryptography.SHA256.HashData(png))}"
                                     : $"CLIP {from.Name} {JsonSerializer.Serialize(content.Text)}");
        return true;
    }

    public bool AcceptsFiles => true;

    public void Transfer(TransferUpdate update)
    {
        if (update.Phase is TransferPhase.Finished or TransferPhase.Failed)
            Print($"TRANSFER {(update.Incoming ? "IN" : "OUT")} {update.Phase} {update.Bytes} {string.Join("|", update.Paths ?? [])} {update.Error}");
    }
}

/// <summary>Testowy ekran: klatki z numerem, zdarzenia wypisywane; kursor „wyjeżdża” po 100 pkt w lewo.</summary>
sealed class TestScreen(RecordedH264? recorded) : IScreenSource, IInputSink
{
    private int _frames;
    public bool SupportsH264 => recorded != null;
    public void RequestKeyframe() => recorded?.RequestKeyframe();
    private double _x;
    private Action<double>? _leave;

    public ScreenSettings? Last;

    public Task<ScreenFrame> CaptureAsync(ScreenSettings settings, ScreenCodec codec = ScreenCodec.Jpeg) =>
        codec == ScreenCodec.H264 && recorded != null ? Task.FromResult(recorded.Next()) :
        Task.FromResult(new ScreenFrame(System.Text.Encoding.UTF8.GetBytes($"klatka {Interlocked.Increment(ref _frames)}"), Math.Min((Last = settings).MaxWidth, 800), 500));

    public void Apply(InputEvent e, PairedPeer from)
    {
        Console.WriteLine($"INPUT {e.ToJson().ToJsonString()}");
        if (e.Kind == InputKind.Relative)
        {
            _x += e.X;
            if (_x < -100 && _leave is { } leave) { _leave = null; leave(0.25); }
        }
    }

    public void BeginShared(ScreenEdge edge, double position, int? display, PairedPeer from, Action<double> onLeave)
    {
        Console.WriteLine($"SHARED {edge.Name()} {position.ToString("0.00", System.Globalization.CultureInfo.InvariantCulture)}{(display is { } d ? $" display={d}" : "")}");
        _x = 0;
        _leave = onLeave;
    }

    public void EndShared() => Console.WriteLine("SHARED END");

    public IReadOnlyList<DisplayInfo> Displays => [new(0, "Główny", 1920, 1080, true), new(1, "Ekran 2", 1080, 1920, false)];

    public void Drag(string batch, IReadOnlyList<string> names) => Console.WriteLine($"DRAG {batch} {string.Join("|", names)}");
}

/// <summary>Nagrany strumień H.264 (z kodera Maca): odtwarzany w kółko; prośba o klatkę kluczową — skok do najbliższej kluczowej.</summary>
sealed class RecordedH264
{
    private readonly List<(bool Key, byte[] Data)> _frames = [];
    private int _index;
    private bool _wantKey = true;

    public static RecordedH264 Load(string path)
    {
        var recorded = new RecordedH264();
        var bytes = File.ReadAllBytes(path);
        for (int i = 0; i + 5 <= bytes.Length;)
        {
            bool key = bytes[i] == 1;
            int length = System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(bytes.AsSpan(i + 1));
            recorded._frames.Add((key, bytes.AsSpan(i + 5, length).ToArray()));
            i += 5 + length;
        }
        return recorded;
    }

    public void RequestKeyframe()
    {
        lock (_frames) _wantKey = true;
    }

    public ScreenFrame Next()
    {
        lock (_frames)
        {
            if (_wantKey)
            {
                while (!_frames[_index % _frames.Count].Key) _index++;
                _wantKey = false;
            }
            var (key, data) = _frames[_index % _frames.Count];
            _index++;
            return new ScreenFrame(data, 320, 180, Codec: ScreenCodec.H264, IsKey: key);
        }
    }
}

