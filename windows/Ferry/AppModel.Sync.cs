using System.IO;
using System.Text.Json;
using System.Windows.Threading;
using Ferry.Core;

namespace Ferry;

/// <summary>Stan synchronizacji z jednym komputerem albo folderu grupy.</summary>
public sealed class SyncStateVM : Observable
{
    private bool _syncing;
    private string _text = "Czekam na drugi komputer…";
    public bool Syncing { get => _syncing; set => Set(ref _syncing, value); }
    public string Text { get => _text; set => Set(ref _text, value); }
}

/// <summary>Ferry Sync z kilkoma komputerami — każdy w swoim folderze Ferry Sync\&lt;nazwa&gt; (PROTOCOL 6.3, 8.2, 8.3), jak na Macu.</summary>
public sealed partial class AppModel
{
    public string SyncRoot { get; }
    private readonly DispatcherTimer _syncTimer;
    private readonly Dictionary<string, SyncFolder> _syncFolders = new();
    private readonly Dictionary<string, SyncStateVM> _syncStates = new();
    private readonly Dictionary<string, string?> _syncSignatures = new();
    private readonly Dictionary<string, DateTime> _lastSyncRounds = new();
    private readonly HashSet<string> _syncRequests = [], _syncRunning = [], _askingSync = [];
    /// <summary>Decyzja dla zmian Ferry Sync od danego komputera obowiązuje przez chwilę (cała runda = jedno pytanie).</summary>
    private readonly Dictionary<string, (bool Accept, DateTime Until)> _syncDecisions = new();
    private bool _syncing => _syncRunning.Count > 0;

    public IReadOnlyList<string> SyncPeerIds => Settings.SyncPeerIds;
    public bool IsSyncing(string peerId) => Settings.SyncPeerIds.Contains(peerId);
    public bool IsSyncLeader(string peerId) => string.CompareOrdinal(Node.Identity.Id, peerId) < 0;

    public SyncStateVM SyncState(string key)
    {
        if (!_syncStates.TryGetValue(key, out var state)) _syncStates[key] = state = new SyncStateVM();
        return state;
    }

    /// <summary>Wiersz „Ferry Sync · PC, Mac” w okienku nad zasobnikiem.</summary>
    public string SyncTitle => Settings.SyncPeerIds.Count == 0 ? ""
        : "Ferry Sync · " + string.Join(", ", Settings.SyncPeerIds.Select(id => Devices.FirstOrDefault(d => d.Id == id)?.Name ?? Store.Get(id)?.Name ?? "?"));
    public bool HasSync => Settings.SyncPeerIds.Count > 0;
    public string SyncStatus => Settings.SyncPeerIds.Count == 1 ? SyncState(Settings.SyncPeerIds[0]).Text
        : string.Join(" · ", Settings.SyncPeerIds.Select(id => SyncState(id)).Select(s => s.Text).Distinct());

    private void RaiseSync() => Raise(nameof(SyncTitle), nameof(HasSync), nameof(SyncStatus), nameof(SyncPeerIds));

    public void SetSync(DeviceVM device, bool on) => SetSync(device.Id, on);

    public void SetSync(string peerId, bool on)
    {
        if (on)
        {
            if (Settings.SyncPeerIds.Contains(peerId)) return;
            Settings.SyncPeerIds.Add(peerId);
            Settings.Save();
            Directory.CreateDirectory(SyncFolderOf(peerId).Root);
            SyncState(peerId).Text = "Czekam na drugi komputer…";
        }
        else
        {
            if (!Settings.SyncPeerIds.Remove(peerId)) return;
            Settings.Save();
            _syncStates.Remove(peerId);
            _syncSignatures.Remove(peerId);
            // Po ponownym włączeniu pierwsza runda zaczyna od zera (stara baza mogłaby usunąć pliki).
            try { File.Delete(BasePath(peerId)); } catch (Exception) { }
        }
        RaiseSync();
    }

    /// <summary>Folder komputera: Ferry Sync\&lt;nazwa&gt; — nazwa ustalona raz (zmiana nazwy komputera nie przenosi plików).</summary>
    public SyncFolder SyncFolderOf(string peerId)
    {
        if (_syncFolders.TryGetValue(peerId, out var folder)) return folder;
        folder = new SyncFolder(Path.Combine(SyncRoot, SyncFolderName(peerId)));
        _syncFolders[peerId] = folder;
        return folder;
    }

    public string SyncFolderName(string peerId) =>
        SyncFolderName(peerId, Store.Get(peerId)?.Name ?? Devices.FirstOrDefault(d => d.Id == peerId)?.Name ?? "Komputer");

    /// <summary>Nazwa folderu w Ferry Sync dla klucza (komputer albo „group:&lt;id&gt;”), ustalona raz i niepowtarzalna.</summary>
    public string SyncFolderName(string key, string wanted)
    {
        lock (Settings.SyncFolderNames)
        {
            if (Settings.SyncFolderNames.TryGetValue(key, out var known)) return known;
            var @base = FileNames.Sanitize(wanted).Replace('/', ' ').Trim();
            if (@base.Length == 0 || @base.StartsWith('.')) @base = "Komputer";
            var name = @base;
            for (int n = 2; Settings.SyncFolderNames.Values.Contains(name, StringComparer.OrdinalIgnoreCase); n++) name = $"{@base} {n}";
            Settings.SyncFolderNames[key] = name;
            Settings.Save();
            return name;
        }
    }

    /// <summary>Do 1.7: jeden komputer i cały Ferry Sync. Zawartość przenosimy do folderu tego komputera
    /// (ścieżki są względne, więc zapamiętana baza synchronizacji dalej pasuje).</summary>
    private void MigrateLegacySync()
    {
        if (Settings.SyncPeerId is not { } legacy) return;
        Settings.SyncPeerId = null;
        if (!Settings.SyncPeerIds.Contains(legacy)) Settings.SyncPeerIds.Add(legacy);
        Settings.Save();
        MoveLegacySyncContents(SyncRoot, SyncFolderOf(legacy).Root);
    }

    /// <summary>Wszystko z root (poza folderem docelowym) trafia do target; nic nie jest nadpisywane.</summary>
    public static void MoveLegacySyncContents(string root, string target)
    {
        Directory.CreateDirectory(target);
        var targetName = Path.GetFileName(target.TrimEnd(Path.DirectorySeparatorChar));
        foreach (var item in Directory.EnumerateFileSystemEntries(root).ToList())
        {
            var name = Path.GetFileName(item);
            if (name.Equals(targetName, StringComparison.OrdinalIgnoreCase) || name.Equals("desktop.ini", StringComparison.OrdinalIgnoreCase)) continue;
            var destination = Path.Combine(target, name);
            if (File.Exists(destination) || Directory.Exists(destination)) continue;
            try
            {
                if (Directory.Exists(item)) Directory.Move(item, destination); else File.Move(item, destination);
            }
            catch (Exception) { }
        }
    }

    private static string BasePath(string key) => Path.Combine(Settings.Folder, $"sync-{key}.json");

    private static Dictionary<string, string> LoadBase(string key)
    {
        try { return File.Exists(BasePath(key)) ? JsonSerializer.Deserialize<Dictionary<string, string>>(File.ReadAllText(BasePath(key))) ?? new() : new(); }
        catch (Exception) { return new(); }
    }

    private static void SaveBase(string key, Dictionary<string, string> @base) =>
        File.WriteAllText(BasePath(key), JsonSerializer.Serialize(@base));

    public SyncFolder? SyncFolderFor(PairedPeer peer) => Settings.SyncPeerIds.Contains(peer.Id) ? SyncFolderOf(peer.Id) : null;

    public void SyncPoked(PairedPeer peer) => _ui.BeginInvoke(() =>
    {
        if (!Settings.SyncPeerIds.Contains(peer.Id)) return;
        _syncRequests.Add(peer.Id);
        SyncNow(peer.Id);
    });

    /// <summary>Co 5 s, dla każdego komputera: zmiana w folderze → prowadzący synchronizuje, druga strona daje znać; prowadzący i tak co 30 s.</summary>
    private void SyncTick()
    {
        foreach (var peerId in Settings.SyncPeerIds.ToList()) SyncTick(peerId);
        GroupSyncTick();
    }

    /// <summary>Foldery, których skrót liczy się w tle (przeglądanie dużego folderu co 5 s w wątku okna przycinało okno).</summary>
    private readonly HashSet<string> _syncSigning = [];

    private void SyncTick(string peerId)
    {
        if (_syncRunning.Contains(peerId) || _syncSigning.Contains(peerId) || Devices.FirstOrDefault(d => d.Id == peerId) is not { Online: true }) return;
        // Bez zmian na dysku (nasłuch) — przegląd rzadziej; prośba drugiej strony — zawsze.
        if (!ShouldScanSync(peerId, _syncRequests.Contains(peerId))) return;
        var folder = SyncFolderOf(peerId);
        _syncSigning.Add(peerId);
        _ = Task.Run(folder.Signature).ContinueWith(t => _ui.BeginInvoke(() =>
        {
            _syncSigning.Remove(peerId);
            if (t.IsCompletedSuccessfully && !_syncRunning.Contains(peerId) && Settings.SyncPeerIds.Contains(peerId)
                && Devices.FirstOrDefault(d => d.Id == peerId) is { Online: true } device)
                ApplySyncSignature(peerId, device, t.Result);
        }));
    }

    private void ApplySyncSignature(string peerId, DeviceVM device, string signature)
    {
        _syncSignatures.TryGetValue(peerId, out var previous);
        var changed = previous != null && signature != previous;
        _syncSignatures[peerId] = signature;
        if (IsSyncLeader(peerId))
        {
            if (previous == null || changed || _syncRequests.Contains(peerId)
                || DateTime.UtcNow - _lastSyncRounds.GetValueOrDefault(peerId) > TimeSpan.FromSeconds(30)) SyncNow(peerId);
        }
        else if (changed && Address(device) is { } a)
        {
            _ = Task.Run(async () => { try { await Node.PokeSyncAsync(a.Item1, a.Item2, a.Item3); } catch (Exception) { } });
        }
    }

    /// <summary>Runda ze wszystkimi komputerami.</summary>
    public void SyncNow()
    {
        foreach (var peerId in Settings.SyncPeerIds.ToList()) SyncNow(peerId);
    }

    /// <summary>Tyle usunięć moich plików w jednej rundzie = zawsze pytanie (zabezpieczenie przed masowym usunięciem).</summary>
    private bool? DecisionFor(string key, List<SyncAction> actions) =>
        !Settings.ConfirmSyncChanges && !SyncPlanner.IsMassDeletion(actions) ? true
        : _syncDecisions.TryGetValue(key, out var d) && d.Until > DateTime.UtcNow ? d.Accept : null;

    /// <summary>Runda synchronizacji teraz (tylko prowadzący; druga strona prosi go przez poke).</summary>
    public void SyncNow(string peerId)
    {
        if (!Settings.SyncPeerIds.Contains(peerId) || _syncRunning.Contains(peerId) || Devices.FirstOrDefault(d => d.Id == peerId) is not { } device) return;
        if (Address(device) is not { } address) return;
        var (peer, host, port) = address;
        if (!IsSyncLeader(peerId))
        {
            _ = Task.Run(async () => { try { await Node.PokeSyncAsync(peer, host, port); } catch (Exception) { } });
            return;
        }
        var state = SyncState(peerId);
        _syncRunning.Add(peerId);
        state.Syncing = true;
        _syncRequests.Remove(peerId);
        _lastSyncRounds[peerId] = DateTime.UtcNow;
        var folder = SyncFolderOf(peerId);
        var @base = LoadBase(peerId);
        // Decyzja liczona na wątku interfejsu (słowniki nie są wielowątkowe) — przekazujemy gotową funkcję na kopii.
        var decision = _syncDecisions.TryGetValue(peerId, out var d) && d.Until > DateTime.UtcNow ? d.Accept : (bool?)null;
        var askAlways = Settings.ConfirmSyncChanges;
        _ = Task.Run(async () =>
        {
            string text;
            List<SyncAction>? needs = null;
            bool paused = false;
            try
            {
                var (newBase, report) = await Node.SyncRoundAsync(peer, host, port, folder, @base,
                    actions => !askAlways && !SyncPlanner.IsMassDeletion(actions) ? true : decision);
                SaveBase(peerId, newBase);
                text = Describe(report);
            }
            catch (SyncNeedsApprovalException e) { needs = e.Actions; text = "Czekam na Twoją decyzję…"; }
            catch (FerryException e) when (e.Code == "paused") { paused = true; text = e.Message; }
            catch (FerryException e) when (e.Code == "disabled") { text = "Na drugim komputerze włącz synchronizację z tym komputerem."; }
            catch (FerryException e) when (e.Code == "unsupported") { text = "Drugi komputer ma starszą wersję Ferry — zaktualizuj go."; }
            catch (Exception e) { text = Describe(e, peerId); }
            var signatureAfter = folder.Signature(); // tu jesteśmy w tle — nie w wątku okna
            await _ui.InvokeAsync(() =>
            {
                _syncRunning.Remove(peerId);
                state.Syncing = false;
                state.Text = text;
                _syncSignatures[peerId] = signatureAfter;
                if (paused) NotePausedByPeer(peerId);
                if (needs != null) AskSyncApproval(peerId, peerId, device.Name, needs, $"{device.Name} chce zmienić pliki w Ferry Sync");
                RaiseSync();
            });
        });
    }

    private static string Describe(SyncReport report) =>
        report.IsEmpty ? $"Zsynchronizowano · {DateTime.Now:HH:mm}"
        : $"Zsynchronizowano · {DateTime.Now:HH:mm} · ↓{report.Pulled} ↑{report.Pushed}"
          + (report.Deleted > 0 ? $" · usunięto {report.Deleted}" : "") + (report.Conflicts > 0 ? $" · konflikty {report.Conflicts}" : "");

    /// <summary>Prowadzący znalazł zmiany nadpisujące/usuwające moje pliki: pytanie (2 min), potem runda z decyzją.</summary>
    private void AskSyncApproval(string key, string stateKey, string name, List<SyncAction> actions, string title, Action? again = null)
    {
        if (!_askingSync.Add(key)) return;
        var names = string.Join(", ", actions.Take(3).Select(a => Path.GetFileName(a.Path)));
        var more = actions.Count > 3 ? $" i {actions.Count - 3} innych" : "";
        var detail = actions.Any(a => a.Kind == SyncKind.DeleteLocal) ? $"Zmiana lub usunięcie: {names}{more}" : $"Zmiana: {names}{more}";
        SyncState(stateKey).Text = "Czekam na Twoją decyzję…";
        _ = RequestApprovalAsync(title, detail, TimeSpan.FromMinutes(2)).ContinueWith(t => _ui.BeginInvoke(() =>
        {
            _askingSync.Remove(key);
            _syncDecisions[key] = (t.Result, DateTime.UtcNow.AddMinutes(2));
            _syncRequests.Add(key);
            if (again != null) again(); else SyncNow(key);
        }));
    }

    /// <summary>Folder komputera albo cały Ferry Sync.</summary>
    public void OpenSyncFolder(string? peerId = null)
    {
        var path = peerId != null ? SyncFolderOf(peerId).Root : SyncRoot;
        Directory.CreateDirectory(path);
        KnownFolders.Open(path);
    }

    /// <summary>Lista plików folderu bez liczenia sum (do okna „Sieć”).</summary>
    public static IReadOnlyList<NetworkGraph.SyncFile> ListFiles(string root, int limit = 5000)
    {
        var result = new List<NetworkGraph.SyncFile>();
        if (!Directory.Exists(root)) return result;
        try
        {
            foreach (var file in Directory.EnumerateFiles(root, "*", new EnumerationOptions { RecurseSubdirectories = true, AttributesToSkip = FileAttributes.Hidden | FileAttributes.System | FileAttributes.ReparsePoint }))
            {
                var relative = Path.GetRelativePath(root, file).Replace('\\', '/');
                if (relative.Split('/').Any(SyncFolder.IsIgnored)) continue;
                long size;
                try { size = new FileInfo(file).Length; } catch (Exception) { continue; }
                result.Add(new NetworkGraph.SyncFile(relative, size));
                if (result.Count >= limit) break;
            }
        }
        catch (Exception) { }
        return result;
    }
}
