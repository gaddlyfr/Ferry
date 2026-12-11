using System.Text.Json;
using System.Text.Json.Serialization;

namespace Ferry.Core;

/// <summary>Grupa połączeń (PROTOCOL 9): kto zna PIN, dołącza i paruje się ze wszystkimi członkami.</summary>
public sealed record FerryGroup(string Id, string Name, string Pin)
{
    public DateTime CreatedAt { get; init; } = DateTime.UtcNow;
    /// <summary>Błędne PIN-y (przychodzące i nasze); od <see cref="MaxFailures"/> grupa jest zablokowana do „Odblokuj”.</summary>
    public int Failures { get; init; }

    public const int MaxFailures = 10;
    public const int MaxNameLength = 40;

    [JsonIgnore] public bool Locked => Failures >= MaxFailures;

    public static string CleanName(string text)
    {
        var clean = new string(text.Trim().Where(c => c is not ('\r' or '\n')).ToArray());
        return clean.Length > MaxNameLength ? clean[..MaxNameLength] : clean;
    }
}

/// <summary>Grupy w %APPDATA%\Ferry\groups.json (są w nich PIN-y — folder tylko użytkownika). Bezpieczny dla wielu wątków.</summary>
public sealed class GroupStore
{
    private static readonly JsonSerializerOptions Json = new() { WriteIndented = true, PropertyNamingPolicy = JsonNamingPolicy.CamelCase };
    private readonly string _path;
    private readonly object _lock = new();
    private readonly Dictionary<string, FerryGroup> _groups = new();

    public event Action? Changed;

    public GroupStore(string directory)
    {
        Directory.CreateDirectory(directory);
        _path = Path.Combine(directory, "groups.json");
        try
        {
            if (File.Exists(_path))
                foreach (var group in JsonSerializer.Deserialize<List<FerryGroup>>(File.ReadAllText(_path), Json) ?? [])
                    _groups[group.Id] = group;
        }
        catch (Exception) { /* uszkodzony plik — bez grup */ }
    }

    public IReadOnlyList<FerryGroup> All
    {
        get { lock (_lock) return _groups.Values.OrderBy(g => g.Name, StringComparer.CurrentCultureIgnoreCase).ToList(); }
    }

    public FerryGroup? Get(string id)
    {
        lock (_lock) return _groups.GetValueOrDefault(id);
    }

    public void Save(FerryGroup group)
    {
        lock (_lock) _groups[group.Id] = group;
        Persist();
    }

    public void Remove(string id)
    {
        lock (_lock) _groups.Remove(id);
        Persist();
    }

    /// <summary>Błędny PIN w tej grupie; zwraca, czy grupa jest teraz zablokowana.</summary>
    public bool NoteFailure(string id)
    {
        bool locked;
        lock (_lock)
        {
            if (!_groups.TryGetValue(id, out var group)) return false;
            group = group with { Failures = group.Failures + 1 };
            _groups[id] = group;
            locked = group.Locked;
        }
        Persist();
        return locked;
    }

    public void Unlock(string id)
    {
        lock (_lock)
        {
            if (_groups.TryGetValue(id, out var group)) _groups[id] = group with { Failures = 0 };
        }
        Persist();
    }

    private void Persist()
    {
        List<FerryGroup> list;
        lock (_lock) list = _groups.Values.ToList();
        try
        {
            var temp = _path + ".tmp";
            File.WriteAllText(temp, JsonSerializer.Serialize(list, Json));
            File.Move(temp, _path, true);
        }
        catch (Exception) { }
        Changed?.Invoke();
    }
}
