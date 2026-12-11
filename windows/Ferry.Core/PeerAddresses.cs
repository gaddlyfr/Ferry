namespace Ferry.Core;

/// <summary>Znane adresy sparowanych komputerów ze wszystkich źródeł — do odzyskania łączności po zmianie IP, przy kilku
/// interfejsach albo gdy rozgłoszenia nie docierają. Każdy adres jest potwierdzany uzgadnianiem z kluczem parowania
/// (w <c>OpenSessionAsync</c>), więc obce urządzenie pod starym adresem nie zostanie użyte. Odpowiednik Ferry/Net/PeerAddresses.swift.</summary>
public sealed class PeerAddresses
{
    public readonly record struct Address(string Host, int Port);

    /// <summary>Źródło adresu (mniejsza wartość = pewniejsze).</summary>
    public enum Source { Success = 0, Beacon = 1, Incoming = 2, Manual = 3, Last = 4 }

    private sealed class Entry
    {
        public Source Source;
        public DateTime Seen;
        public DateTime? FailedAt;
    }

    public static readonly TimeSpan Freshness = TimeSpan.FromSeconds(120);
    public static readonly TimeSpan FailurePenalty = TimeSpan.FromSeconds(30);
    public const int MaxCandidates = 6;

    private readonly object _lock = new();
    private readonly Dictionary<string, Dictionary<Address, Entry>> _entries = [];
    private readonly Dictionary<string, DateTime> _lastSuccess = [];
    private readonly Dictionary<string, DateTime> _lastAllFailed = [];

    public void Note(string peerId, string host, int port, Source source, DateTime? at = null)
    {
        if (string.IsNullOrEmpty(host)) return;
        var date = at ?? DateTime.UtcNow;
        lock (_lock)
        {
            if (!_entries.TryGetValue(peerId, out var map)) _entries[peerId] = map = [];
            var address = new Address(host, port);
            if (!map.TryGetValue(address, out var entry)) map[address] = entry = new Entry { Source = source, Seen = date };
            if (source < entry.Source) entry.Source = source;
            if (date > entry.Seen) entry.Seen = date;
            if (source == Source.Success)
            {
                entry.FailedAt = null;
                entry.Source = Source.Success;
                _lastSuccess[peerId] = date;
                _lastAllFailed.Remove(peerId);
            }
        }
    }

    public void NoteFailure(string peerId, string host, int port, DateTime? at = null)
    {
        var date = at ?? DateTime.UtcNow;
        lock (_lock)
        {
            if (!_entries.TryGetValue(peerId, out var map)) _entries[peerId] = map = [];
            var address = new Address(host, port);
            if (!map.TryGetValue(address, out var entry))
            {
                map[address] = new Entry { Source = Source.Last, Seen = DateTime.MinValue, FailedAt = date };
                return;
            }
            entry.FailedAt = date;
            // Adres, który przestał działać, nie jest już „sprawdzony”.
            if (entry.Source == Source.Success) entry.Source = Source.Last;
        }
    }

    /// <summary>Żaden znany adres nie zadziałał przy ostatniej próbie (status „w sieci, ale nie można się połączyć”).</summary>
    public void NoteAllFailed(string peerId, DateTime? at = null)
    {
        lock (_lock) _lastAllFailed[peerId] = at ?? DateTime.UtcNow;
    }

    public bool IsUnreachable(string peerId, DateTime? now = null, TimeSpan? window = null)
    {
        var current = now ?? DateTime.UtcNow;
        lock (_lock)
        {
            if (!_lastAllFailed.TryGetValue(peerId, out var failed) || current - failed >= (window ?? TimeSpan.FromSeconds(60))) return false;
            return (_lastSuccess.TryGetValue(peerId, out var ok) ? ok : DateTime.MinValue) < failed;
        }
    }

    public void Forget(string peerId)
    {
        lock (_lock)
        {
            _entries.Remove(peerId);
            _lastSuccess.Remove(peerId);
            _lastAllFailed.Remove(peerId);
        }
    }

    /// <summary>Kolejność prób: najpierw <paramref name="preferred"/>, potem świeże adresy wg źródła i czasu, dalej ręczny
    /// i ostatni; adresy, które niedawno zawiodły, na końcu.</summary>
    public List<Address> Candidates(string peerId, Address? preferred, Address? manual = null, Address? last = null, DateTime? now = null)
    {
        var current = now ?? DateTime.UtcNow;
        lock (_lock)
        {
            var known = _entries.TryGetValue(peerId, out var map)
                ? map.ToDictionary(e => e.Key, e => new Entry { Source = e.Value.Source, Seen = e.Value.Seen, FailedAt = e.Value.FailedAt })
                : [];
            if (manual is { } m && !known.ContainsKey(m)) known[m] = new Entry { Source = Source.Manual, Seen = DateTime.MinValue };
            if (last is { } l && !known.ContainsKey(l)) known[l] = new Entry { Source = Source.Last, Seen = DateTime.MinValue };
            bool Fresh(Entry e) => current - e.Seen < Freshness;
            bool FailedRecently(Entry e) => e.FailedAt is { } f && current - f < FailurePenalty;
            var ordered = known
                .OrderBy(e => FailedRecently(e.Value) ? 1 : 0)
                .ThenBy(e => Fresh(e.Value) || e.Value.Source >= Source.Manual ? 0 : 1)
                .ThenBy(e => (int)e.Value.Source)
                .ThenByDescending(e => e.Value.Seen)
                .Select(e => e.Key).ToList();
            var result = new List<Address>();
            if (preferred is { } p && !(known.TryGetValue(p, out var pe) && FailedRecently(pe))) result.Add(p);
            foreach (var address in ordered) if (!result.Contains(address)) result.Add(address);
            if (preferred is { } p2 && !result.Contains(p2)) result.Add(p2);
            return result.Take(MaxCandidates).ToList();
        }
    }
}
