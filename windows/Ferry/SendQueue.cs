using System.IO;
using System.Text.Json;

namespace Ferry;

/// <summary>Pliki czekające na urządzenie, które jest poza siecią.</summary>
public sealed record QueuedSend(Guid Id, string PeerId, List<string> Paths, DateTime Added);

/// <summary>Kolejka „wyślij, gdy się pojawi” (%APPDATA%\Ferry\queue.json) — przetrwa ponowne uruchomienie.</summary>
public sealed class SendQueue
{
    private readonly string _path;
    private readonly List<QueuedSend> _items = [];

    public SendQueue(string folder)
    {
        _path = Path.Combine(folder, "queue.json");
        try
        {
            if (File.Exists(_path)) _items.AddRange(JsonSerializer.Deserialize<List<QueuedSend>>(File.ReadAllText(_path)) ?? []);
        }
        catch (Exception) { /* uszkodzona kolejka — pusta */ }
    }

    public IReadOnlyList<QueuedSend> For(string peerId) => _items.Where(i => i.PeerId == peerId).ToList();

    public void Add(string peerId, IEnumerable<string> paths)
    {
        var list = paths.ToList();
        if (list.Count == 0) return;
        _items.Add(new QueuedSend(Guid.NewGuid(), peerId, list, DateTime.UtcNow));
        Save();
    }

    /// <summary>Zabiera wszystko dla urządzenia (do wysłania). Pliki, których już nie ma, są pomijane.</summary>
    public List<string> Take(string peerId)
    {
        var taken = _items.Where(i => i.PeerId == peerId).ToList();
        if (taken.Count == 0) return [];
        _items.RemoveAll(i => i.PeerId == peerId);
        Save();
        return taken.SelectMany(i => i.Paths).Distinct().Where(p => File.Exists(p) || Directory.Exists(p)).ToList();
    }

    public void Clear(string peerId)
    {
        if (_items.RemoveAll(i => i.PeerId == peerId) > 0) Save();
    }

    private void Save()
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(_path)!);
            File.WriteAllText(_path, JsonSerializer.Serialize(_items));
        }
        catch (Exception) { /* trudno — kolejka zostaje w pamięci */ }
    }
}
