namespace Ferry.Core;

public enum GraphKind { Me, Device, Folder, SyncFile, Received, Sent, Group }

/// <summary>Kulka w oknie „Sieć”: ten komputer, drugi komputer, wspólny folder, plik albo grupa (jak NetworkGraph.swift).</summary>
public sealed record GraphNode(string Id, GraphKind Kind, string Label)
{
    public string? Path { get; init; }
    public long Size { get; init; }
    /// <summary>Urządzenie, do którego kulka należy (plik z historii, wspólny folder).</summary>
    public string? DeviceId { get; init; }
    public DateTime? Date { get; init; }
    /// <summary>Podfolder wspólnego folderu: ile plików ma w środku (cały podfolder = jedna kulka); grupa: liczba członków z tym.</summary>
    public int ItemCount { get; init; }
    /// <summary>Grupa, do której kulka należy (przesyłka albo folder grupy) — wtedy ma kolor grupy.</summary>
    public string? GroupId { get; init; }
    // Device
    public string Platform { get; init; } = "";
    public bool Online { get; init; }
    public bool Paired { get; init; }
    // Folder: wierzchołek (Ferry Sync/<nazwa>) czy podfolder; Group: zablokowana
    public bool Top { get; init; }
    public bool Locked { get; init; }

    public bool IsFile => Kind is GraphKind.SyncFile or GraphKind.Received or GraphKind.Sent;
}

/// <summary>Połączenie dwóch kulek; Length — długość sprężyny w układzie sił.</summary>
public sealed record GraphLink(int A, int B, float Length);

/// <summary>Komputer na liście (sparowany i/lub w sieci).</summary>
public sealed record GraphDevice(string Id, string Name, string Platform, bool Paired, bool Online);

/// <summary>Wpis historii przesyłek potrzebny do grafu.</summary>
public sealed record GraphHistory(DateTime Date, string? PeerId, string PeerName, bool Incoming, bool Ok, IReadOnlyList<string> Paths, string? GroupId = null);

/// <summary>Graf sieci: ten komputer w środku, komputery wokół, przy każdym jego pliki (wspólny folder, odebrane, wysłane), grupy.</summary>
public sealed class NetworkGraph
{
    public sealed record SyncFile(string Path, long Size);

    /// <summary>Folder Ferry Sync jednego komputera (Ferry Sync\&lt;nazwa&gt;) z listą plików; GroupId — folder grupy.</summary>
    public sealed record SyncFolderInfo(string DeviceId, string Name, string Root, IReadOnlyList<SyncFile> Files, string? GroupId = null);

    /// <summary>Grupa połączeń z członkami (id komputerów, bez tego).</summary>
    public sealed record GroupInfo(string Id, string Name, IReadOnlyList<string> MemberIds, bool Locked = false);

    public const int SyncFileLimit = 400;
    public const int HistoryPerDevice = 40;

    private readonly List<GraphNode> _nodes = [];
    private readonly List<GraphLink> _links = [];
    private readonly List<string> _deviceIds = [];
    private readonly Dictionary<string, int> _colorSlots = new();
    private readonly HashSet<string> _offline = [];

    public IReadOnlyList<GraphNode> Nodes => _nodes;
    public IReadOnlyList<GraphLink> Links => _links;
    /// <summary>Widoczne komputery po kolei.</summary>
    public IReadOnlyList<string> DeviceIds => _deviceIds;
    /// <summary>Kolor z palety na stałe przypisany komputerowi — nowy komputer w sieci nie przestawia innych.</summary>
    public IReadOnlyDictionary<string, int> ColorSlots => _colorSlots;
    /// <summary>Kolory wybrane przez użytkownika (id komputera albo „me” → 0xRRGGBB).</summary>
    public IReadOnlyDictionary<string, int> CustomColors { get; private set; } = new Dictionary<string, int>();

    public int? ColorSlot(string? deviceId) => deviceId != null && _colorSlots.TryGetValue(deviceId, out var s) ? s : null;
    /// <summary>Komputery poza siecią — one i wszystko, co do nich należy, są szare.</summary>
    public bool IsOffline(string? deviceId) => deviceId != null && _offline.Contains(deviceId);

    public int FileCount => _nodes.Count(n => n.IsFile);
    public int DeviceCount => _nodes.Count(n => n.Kind == GraphKind.Device);
    public int GroupCount => _nodes.Count(n => n.Kind == GraphKind.Group);

    public int? IndexOf(string id)
    {
        var i = _nodes.FindIndex(n => n.Id == id);
        return i < 0 ? null : i;
    }

    private int Add(GraphNode node, int? parent, float length)
    {
        _nodes.Add(node);
        var index = _nodes.Count - 1;
        if (parent is { } p) _links.Add(new GraphLink(p, index, length));
        return index;
    }

    /// <summary>Rodzic węzła = drugi koniec pierwszego połączenia do węzła dodanego wcześniej (układ startowy kładzie dziecko obok).</summary>
    public int? Parent(int index)
    {
        foreach (var link in _links)
        {
            if (link.B == index && link.A < index) return link.A;
            if (link.A == index && link.B < index) return link.B;
        }
        return null;
    }

    private static readonly StringComparer Names = StringComparer.Create(System.Globalization.CultureInfo.CurrentCulture, ignoreCase: true);

    private static int ByName(string a, string b) => Names.Compare(a, b);

    public static NetworkGraph Build(string meName, IEnumerable<GraphDevice> devices, IEnumerable<SyncFolderInfo> syncFolders,
        IEnumerable<GraphHistory> history, IEnumerable<GroupInfo>? groups = null, bool showSync = true, bool showHistory = true, bool showGroups = true,
        IReadOnlyDictionary<string, int>? customColors = null, IReadOnlyDictionary<string, int>? colorSlots = null)
    {
        var graph = new NetworkGraph { CustomColors = customColors ?? new Dictionary<string, int>() };
        foreach (var (k, v) in colorSlots ?? new Dictionary<string, int>()) graph._colorSlots[k] = v;
        var me = graph.Add(new GraphNode("me", GraphKind.Me, meName), null, 0);
        // Sparowane zawsze, niesparowane tylko w sieci; kolejność stała (po nazwie), żeby układ nie skakał.
        var visible = devices.Where(d => d.Paired || d.Online)
            .OrderBy(d => d.Name, Names).ThenBy(d => d.Id, StringComparer.Ordinal).ToList();
        var deviceIndex = new Dictionary<string, int>();
        foreach (var device in visible)
        {
            graph._deviceIds.Add(device.Id);
            if (!device.Online) graph._offline.Add(device.Id);
            deviceIndex[device.Id] = graph.Add(new GraphNode("dev:" + device.Id, GraphKind.Device, device.Name)
            {
                DeviceId = device.Id, Platform = device.Platform, Online = device.Online, Paired = device.Paired,
            }, me, 70);
        }

        var groupIndex = new Dictionary<string, int>();
        if (showGroups)
        {
            // Grupa wisi między tym komputerem a swoimi członkami.
            foreach (var info in (groups ?? []).OrderBy(g => g.Name, Names))
            {
                var group = graph.Add(new GraphNode("group:" + info.Id, GraphKind.Group, info.Name)
                    { ItemCount = info.MemberIds.Count + 1, GroupId = info.Id, Locked = info.Locked }, me, 50);
                groupIndex[info.Id] = group;
                foreach (var member in info.MemberIds)
                    if (deviceIndex.TryGetValue(member, out var device)) graph._links.Add(new GraphLink(device, group, 50));
            }
        }

        if (showSync)
        {
            foreach (var info in syncFolders.OrderBy(f => f.DeviceId, StringComparer.Ordinal))
            {
                int folder;
                string dev;
                string? owner;
                if (info.GroupId is { } groupId)
                {
                    // Folder grupy przy kulce grupy (gdy grupy są widoczne).
                    if (!groupIndex.TryGetValue(groupId, out var group)) continue;
                    dev = "group-" + groupId;
                    owner = null;
                    folder = graph.Add(new GraphNode("sync:" + dev, GraphKind.Folder, "Ferry Sync/" + info.Name)
                        { Path = info.Root, GroupId = groupId, Top = true }, group, 35);
                }
                else
                {
                    // Każdy wspólny folder wisi między tym komputerem a swoim komputerem.
                    if (!deviceIndex.TryGetValue(info.DeviceId, out var device)) continue;
                    dev = info.DeviceId;
                    owner = dev;
                    folder = graph.Add(new GraphNode("sync:" + dev, GraphKind.Folder, "Ferry Sync/" + info.Name)
                        { Path = info.Root, DeviceId = dev, Top = true }, me, 45);
                    graph._links.Add(new GraphLink(device, folder, 45));
                }
                // Jedna kulka = jeden element na wierzchu folderu: plik albo cały podfolder (z liczbą plików i rozmiarem).
                var subfolders = new Dictionary<string, (int Count, long Size)>();
                var topFiles = new List<SyncFile>();
                foreach (var file in info.Files)
                {
                    var slash = file.Path.IndexOf('/');
                    if (slash > 0)
                    {
                        var name = file.Path[..slash];
                        subfolders.TryGetValue(name, out var c);
                        subfolders[name] = (c.Count + 1, c.Size + file.Size);
                    }
                    else topFiles.Add(file);
                }
                int added = 0;
                foreach (var (name, content) in subfolders.OrderBy(s => s.Key, Names))
                {
                    if (added >= SyncFileLimit) break;
                    added++;
                    graph.Add(new GraphNode($"sync:{dev}/{name}", GraphKind.Folder, name)
                    {
                        Path = System.IO.Path.Combine(info.Root, name), Size = content.Size, DeviceId = owner, ItemCount = content.Count, GroupId = info.GroupId,
                    }, folder, 16);
                }
                foreach (var file in topFiles.OrderBy(f => f.Path, Names))
                {
                    if (added >= SyncFileLimit) break;
                    added++;
                    graph.Add(new GraphNode($"syncf:{dev}:{file.Path}", GraphKind.SyncFile, file.Path)
                    {
                        Path = System.IO.Path.Combine(info.Root, file.Path), Size = file.Size, DeviceId = owner, GroupId = info.GroupId,
                    }, folder, 11);
                }
            }
        }

        if (showHistory)
        {
            var seen = new HashSet<string>();
            var counts = new Dictionary<string, int>();
            int Count(string key) => counts.GetValueOrDefault(key);
            foreach (var entry in history.Where(h => h.Ok).OrderByDescending(h => h.Date))
            {
                if (entry.PeerId is not { } peerId) continue;
                // Przesyłka w grupie: przy kulce grupy (ta sama paczka do kilku członków = jedna kulka na plik).
                if (entry.GroupId is { } groupId && groupIndex.TryGetValue(groupId, out var groupNode))
                {
                    foreach (var path in entry.Paths)
                    {
                        var id = (entry.Incoming ? "gin:" : "gout:") + groupId + ":" + path;
                        if (Count("group:" + groupId) >= HistoryPerDevice || !seen.Add(id)) continue;
                        counts["group:" + groupId] = Count("group:" + groupId) + 1;
                        graph.Add(new GraphNode(id, entry.Incoming ? GraphKind.Received : GraphKind.Sent, FileName(path))
                            { Path = path, DeviceId = entry.Incoming ? peerId : null, Date = entry.Date, GroupId = groupId }, groupNode, 13);
                    }
                    continue;
                }
                // Cała sieć „z pamięci”: komputer znany tylko z historii (np. usunięty z parowania) też jest — na szaro.
                if (!deviceIndex.TryGetValue(peerId, out var device))
                {
                    device = graph.Add(new GraphNode("dev:" + peerId, GraphKind.Device, entry.PeerName) { DeviceId = peerId }, me, 70);
                    deviceIndex[peerId] = device;
                    graph._deviceIds.Add(peerId);
                    graph._offline.Add(peerId);
                }
                foreach (var path in entry.Paths)
                {
                    var id = (entry.Incoming ? "in:" : "out:") + peerId + ":" + path;
                    if (Count(peerId) >= HistoryPerDevice || !seen.Add(id)) continue;
                    counts[peerId] = Count(peerId) + 1;
                    graph.Add(new GraphNode(id, entry.Incoming ? GraphKind.Received : GraphKind.Sent, FileName(path))
                        { Path = path, DeviceId = peerId, Date = entry.Date }, device, 13);
                }
            }
        }
        // Komputery bez przypisanego koloru: najniższy wolny numer palety (po kolei).
        foreach (var id in graph._deviceIds.Where(id => !graph._colorSlots.ContainsKey(id)).ToList())
        {
            var used = graph._colorSlots.Values.ToHashSet();
            graph._colorSlots[id] = Enumerable.Range(0, int.MaxValue).First(s => !used.Contains(s));
        }
        return graph;
    }

    /// <summary>Ostatnia część ścieżki z Windows albo z Maca.</summary>
    private static string FileName(string path) => path.TrimEnd('/', '\\').Split('/', '\\')[^1];
}
