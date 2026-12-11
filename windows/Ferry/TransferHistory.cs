using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Ferry;

/// <summary>Zakończone przesyłanie (historia w %APPDATA%\Ferry\history.json).</summary>
public sealed record HistoryEntry(Guid Id, DateTime Date, string? PeerId, string PeerName, bool Incoming, int Files, long Bytes,
    List<string> Paths, bool Ok, string? Error, double Seconds)
{
    /// <summary>Przesyłka w grupie (PROTOCOL 9.6) — w oknie „Sieć” przy kulce grupy.</summary>
    public string? GroupId { get; init; }
    [JsonIgnore] public string Glyph => Incoming ? "" : "";
    [JsonIgnore] public string Title => $"{(Incoming ? "Od" : "Do")}: {PeerName} · {TransferVM.PluralFiles(Files)}";
    [JsonIgnore] public string Names
    {
        get
        {
            var names = Paths.Select(p => Path.GetFileName(p.TrimEnd('\\', '/'))).Where(n => n.Length > 0).ToList();
            return names.Count <= 3 ? string.Join(", ", names) : $"{string.Join(", ", names.Take(3))} i {names.Count - 3} więcej";
        }
    }
    [JsonIgnore] public string Detail
    {
        get
        {
            var text = $"{Date.ToLocalTime():d MMM, HH:mm} · {TransferVM.FormatBytes(Bytes)}";
            if (Ok && Seconds >= 0.5 && Bytes > 0) text += $" · {TransferVM.FormatBytes((long)(Bytes / Seconds))}/s";
            return text;
        }
    }
    [JsonIgnore] public bool Failed => !Ok;
}

public sealed class TransferHistory
{
    public const int Limit = 200;
    private static readonly JsonSerializerOptions Json = new() { WriteIndented = false };
    private readonly string _path;
    private readonly List<HistoryEntry> _entries = [];

    public event Action? Changed;

    public TransferHistory(string folder)
    {
        _path = Path.Combine(folder, "history.json");
        try
        {
            if (File.Exists(_path)) _entries.AddRange(JsonSerializer.Deserialize<List<HistoryEntry>>(File.ReadAllText(_path), Json) ?? []);
        }
        catch (Exception)
        {
            // Uszkodzona historia — zaczynamy od nowa.
        }
    }

    /// <summary>Najnowsze pierwsze.</summary>
    public IReadOnlyList<HistoryEntry> All => _entries;

    public void Add(HistoryEntry entry)
    {
        _entries.RemoveAll(e => e.Id == entry.Id);
        _entries.Insert(0, entry);
        if (_entries.Count > Limit) _entries.RemoveRange(Limit, _entries.Count - Limit);
        Save();
    }

    public void Clear()
    {
        _entries.Clear();
        Save();
    }

    private void Save()
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(_path)!);
            var temp = _path + ".tmp";
            File.WriteAllText(temp, JsonSerializer.Serialize(_entries, Json));
            File.Move(temp, _path, true);
        }
        catch (Exception) { /* historia nie jest najważniejsza */ }
        Changed?.Invoke();
    }
}
