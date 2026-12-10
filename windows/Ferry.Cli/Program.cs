using System.Text.Json;
using Ferry.Core;

// ferry-cli — Ferry w konsoli (diagnostyka i testy zgodności z wersją na Maca).
//   ferry-cli [--data <folder>] [--name <nazwa>] [--yes] <polecenie>
//   serve [port]                    nasłuchuje (parowanie, schowek, pliki → <data>/dl)
//   devices [sekundy]               pokazuje urządzenia słyszane w sieci
//   pair <host> [port]              paruje
//   clip <host> <port> <id> <tekst> wysyła tekst do sparowanego urządzenia
//   send <host> <port> <id> <pliki…> wysyła pliki/foldery
//   peers                           sparowane urządzenia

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
Directory.CreateDirectory(data);

var idFile = Path.Combine(data, "id.txt");
if (!File.Exists(idFile)) File.WriteAllText(idFile, Guid.NewGuid().ToString().ToLowerInvariant());
var identity = new LocalIdentity(File.ReadAllText(idFile).Trim(), name, "windows");
var store = new PeerStore(data);
var host = new ConsoleHost(yes);
using var node = new FerryNode(identity, store, Path.Combine(data, "dl"), host);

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
            using var discovery = new Discovery(identity, node.Port, b => { });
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
