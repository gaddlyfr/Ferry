using System.IO;
using System.Windows.Threading;

namespace Ferry;

/// <summary>Ferry Sync reaguje na zmiany od razu (jak FolderWatcher z FSEvents na Macu 2.3): FileSystemWatcher na folderze
/// Ferry Sync, a bez zmian foldery są przeglądane co <see cref="SyncIdleScan"/> zamiast co 5 s.</summary>
public sealed partial class AppModel
{
    /// <summary>Bez zgłoszonych zmian folder i tak przeglądany co tyle (zapas na zdarzenia, które system zgubił).</summary>
    public static readonly TimeSpan SyncIdleScan = TimeSpan.FromSeconds(30);

    private FileSystemWatcher? _syncWatcher;
    private DispatcherTimer? _syncDebounce;
    private readonly HashSet<string> _syncDirty = [];
    private readonly Dictionary<string, DateTime> _syncScannedAt = [];

    /// <summary>Czy przejrzeć teraz folder (klucz: id komputera albo „group:id”). Bez działającego nasłuchu — zawsze.</summary>
    private bool ShouldScanSync(string key, bool requested = false)
    {
        EnsureSyncWatcher();
        if (_syncWatcher == null) return true;
        if (!requested && !_syncDirty.Contains(key) && DateTime.UtcNow - _syncScannedAt.GetValueOrDefault(key) < SyncIdleScan) return false;
        _syncDirty.Remove(key);
        _syncScannedAt[key] = DateTime.UtcNow;
        return true;
    }

    private void EnsureSyncWatcher()
    {
        bool needed = Settings.SyncPeerIds.Count > 0 || Settings.SyncGroupIds.Count > 0;
        if (!needed)
        {
            _syncWatcher?.Dispose();
            _syncWatcher = null;
            return;
        }
        if (_syncWatcher != null || !Directory.Exists(SyncRoot)) return;
        try
        {
            var watcher = new FileSystemWatcher(SyncRoot)
            {
                IncludeSubdirectories = true,
                NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.LastWrite | NotifyFilters.Size,
                InternalBufferSize = 64 * 1024,
            };
            // Zdarzenia przychodzą z wątku w tle i seriami — łączone w jedno sprawdzenie po sekundzie ciszy.
            FileSystemEventHandler changed = (_, _) => _ui.BeginInvoke(SyncFolderChanged);
            watcher.Changed += changed;
            watcher.Created += changed;
            watcher.Deleted += changed;
            watcher.Renamed += (_, _) => _ui.BeginInvoke(SyncFolderChanged);
            // Przepełniony bufor albo folder zniknął: wszystko do sprawdzenia, nasłuch od nowa przy następnym zegarze.
            watcher.Error += (_, _) => _ui.BeginInvoke(() =>
            {
                _syncWatcher?.Dispose();
                _syncWatcher = null;
                SyncFolderChanged();
            });
            watcher.EnableRaisingEvents = true;
            _syncWatcher = watcher;
        }
        catch (Exception e)
        {
            WindowsH264.Log($"Ferry Sync: nasłuch zmian niedostępny ({e.Message}) — przegląd co 5 s");
        }
    }

    private void SyncFolderChanged()
    {
        _syncDebounce ??= CreateSyncDebounce();
        _syncDebounce.Stop();
        _syncDebounce.Start();
    }

    private DispatcherTimer CreateSyncDebounce()
    {
        var timer = new DispatcherTimer(DispatcherPriority.Background, _ui) { Interval = TimeSpan.FromSeconds(1) };
        timer.Tick += (_, _) =>
        {
            timer.Stop();
            // Wszystkie foldery do sprawdzenia (przegląd z pamięcią sum jest tani), od razu, bez czekania na zegar.
            foreach (var id in Settings.SyncPeerIds) _syncDirty.Add(id);
            foreach (var id in Settings.SyncGroupIds) _syncDirty.Add($"group:{id}");
            SyncTick();
        };
        return timer;
    }
}
