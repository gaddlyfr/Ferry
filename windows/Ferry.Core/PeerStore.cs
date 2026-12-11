using System.Text.Json;
using System.Text.Json.Serialization;

namespace Ferry.Core;

/// <summary>Sparowane urządzenie (zapisane po udanym parowaniu).</summary>
public sealed record PairedPeer(string Id, string Name, string Platform, byte[] Key)
{
    public string? LastHost { get; init; }
    public int? LastPort { get; init; }
    public DateTime PairedAt { get; init; } = DateTime.UtcNow;
    /// <summary>Stały adres wpisany ręcznie (np. Tailscale/VPN) — nie nadpisują go rozgłoszenia z sieci lokalnej.</summary>
    public string? ManualHost { get; init; }
    public int? ManualPort { get; init; }
    /// <summary>Grupy (PROTOCOL 9), do których oboje należymy — potwierdzone PIN-em.</summary>
    public List<string>? Groups { get; init; }
    /// <summary>Sparowany tylko przez grupę (nie kodem) — wyjście z ostatniej wspólnej grupy go zapomina.</summary>
    public bool? ViaGroup { get; init; }

    [JsonIgnore] public IReadOnlyList<string> GroupIds => Groups ?? [];
}

/// <summary>Sparowane urządzenia w pliku JSON (Windows: %APPDATA%\Ferry\peers.json). Bezpieczne dla wielu wątków.</summary>
public sealed class PeerStore
{
    private static readonly JsonSerializerOptions Json = new()
    {
        WriteIndented = true,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    };

    private readonly string _path;
    private readonly object _lock = new();
    private readonly Dictionary<string, PairedPeer> _peers = new();

    public event Action? Changed;

    public PeerStore(string directory)
    {
        Directory.CreateDirectory(directory);
        _path = Path.Combine(directory, "peers.json");
        try
        {
            if (File.Exists(_path))
                foreach (var peer in JsonSerializer.Deserialize<List<PairedPeer>>(File.ReadAllText(_path), Json) ?? [])
                    _peers[peer.Id] = peer;
        }
        catch (Exception)
        {
            // Uszkodzony plik — zostawiamy kopię i zaczynamy od nowa.
            try { File.Copy(_path, _path + ".bad", true); } catch { /* trudno */ }
        }
    }

    public IReadOnlyList<PairedPeer> All
    {
        get { lock (_lock) return _peers.Values.OrderBy(p => p.Name, StringComparer.CurrentCultureIgnoreCase).ToList(); }
    }

    public PairedPeer? Get(string id)
    {
        lock (_lock) return _peers.GetValueOrDefault(id);
    }

    public byte[]? KeyFor(string id) => Get(id)?.Key;

    public void Save(PairedPeer peer)
    {
        lock (_lock) _peers[peer.Id] = peer;
        Persist();
    }

    /// <summary>Aktualizuje nazwę i adres sparowanego urządzenia (bez zmiany klucza).</summary>
    public void Touch(string id, string? name, string? host, int? port)
    {
        bool changed;
        lock (_lock)
        {
            if (!_peers.TryGetValue(id, out var peer)) return;
            var updated = peer with
            {
                Name = string.IsNullOrEmpty(name) ? peer.Name : name,
                LastHost = host ?? peer.LastHost,
                LastPort = port ?? peer.LastPort,
            };
            changed = updated != peer && (updated.Name != peer.Name || updated.LastHost != peer.LastHost || updated.LastPort != peer.LastPort);
            _peers[id] = updated;
        }
        if (changed) Persist();
    }

    /// <summary>Ustawia albo czyści (null) stały adres urządzenia.</summary>
    public void SetManual(string id, string? host, int? port)
    {
        lock (_lock)
        {
            if (!_peers.TryGetValue(id, out var peer)) return;
            _peers[id] = peer with { ManualHost = host, ManualPort = host == null ? null : port };
        }
        Persist();
    }

    /// <summary>Dopisuje albo usuwa grupę u sparowanego komputera.</summary>
    public void SetGroup(string group, bool member, string id)
    {
        lock (_lock)
        {
            if (!_peers.TryGetValue(id, out var peer) || peer.GroupIds.Contains(group) == member) return;
            var list = peer.GroupIds.ToList();
            if (member) list.Add(group); else list.Remove(group);
            _peers[id] = peer with { Groups = list.Count == 0 ? null : list.Order(StringComparer.Ordinal).ToList() };
        }
        Persist();
    }

    public void Remove(string id)
    {
        lock (_lock) _peers.Remove(id);
        Persist();
    }

    private void Persist()
    {
        List<PairedPeer> list;
        lock (_lock) list = _peers.Values.ToList();
        var temp = _path + ".tmp";
        File.WriteAllText(temp, JsonSerializer.Serialize(list, Json));
        File.Move(temp, _path, true);
        Changed?.Invoke();
    }
}

public static class GuestPeer
{
    /// <summary>Niesparowane urządzenie, do którego wysyłamy jako gość (pusty klucz).</summary>
    public static PairedPeer For(string id, string name, string platform) => new(id, name, platform, []);
}
