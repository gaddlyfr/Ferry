using System.IO;
using System.Text.Json;
using Ferry.Core;

namespace Ferry;

/// <summary>Schowek jak na Macu 2.3 (część AppModel): pliki skopiowane w Eksploratorze idą przez wspólny schowek
/// (PROTOCOL 7.7) i historia schowka może przetrwać ponowne uruchomienie (opcja, bez obrazków).</summary>
public sealed partial class AppModel
{
    /// <summary>Limit plików w schowku — jak na Macu: razem do 100 MB i 500 plików.</summary>
    public const long ClipboardFilesMaxBytes = 100L * 1024 * 1024;
    public const int ClipboardFilesMaxCount = 500;

    private static string ClipHistoryFile => Path.Combine(Settings.Folder, "clip-history.json");

    /// <summary>Pliki skopiowane w Eksploratorze też przez wspólny schowek.</summary>
    public bool ClipboardFiles
    {
        get => Settings.ClipboardFiles;
        set { Settings.ClipboardFiles = value; Settings.Save(); Raise(nameof(ClipboardFiles)); }
    }

    /// <summary>Pamiętaj historię schowka po ponownym uruchomieniu (tylko tekst). Wyłączenie usuwa zapisany plik.</summary>
    public bool KeepClipHistory
    {
        get => Settings.KeepClipHistory;
        set
        {
            Settings.KeepClipHistory = value;
            Settings.Save();
            if (value) SaveClipHistory();
            else try { File.Delete(ClipHistoryFile); } catch (Exception) { }
            Raise(nameof(KeepClipHistory));
        }
    }

    public bool AcceptsClipboardFiles => Settings.ClipboardSync && Settings.ClipboardFiles;

    private void SetupClipboardExtras()
    {
        Clipboard.FilesCopied += BroadcastClipboardFiles;
        Node.ClipboardFilesReceived += (paths, peer) => _ui.BeginInvoke(() =>
        {
            if (!AcceptsClipboardFiles) return;
            Clipboard.WriteFiles(paths);
            LastClipboard = $"Ostatnio z: {peer.Name}, {DateTime.Now:HH:mm} ({TransferVM.PluralFiles(paths.Count)})";
        });
        LoadClipHistory();
        History.CollectionChanged += (_, _) => { if (Settings.KeepClipHistory) SaveClipHistory(); };
    }

    /// <summary>Pliki skopiowane tutaj → do każdego komputera w sieci, który zna clip-files (starsze wersje pomijamy).</summary>
    private void BroadcastClipboardFiles(IReadOnlyList<string> paths)
    {
        if (!Settings.ClipboardSync || !Settings.ClipboardFiles) return;
        var targets = OnlinePaired.Select(d => Address(d)).OfType<(PairedPeer, string, int)>().ToList();
        if (targets.Count == 0) return;
        _ = Task.Run(async () =>
        {
            var items = FileSender.Collect(paths);
            if (items.Count == 0 || items.Count > ClipboardFilesMaxCount || items.Sum(i => i.Size) > ClipboardFilesMaxBytes) return;
            var batch = $"clip-{Guid.NewGuid():N}"[..24];
            foreach (var (peer, host, port) in targets)
            {
                try
                {
                    await Node.SendFilesAsync(paths, peer, host, port, clipBatch: batch);
                }
                catch (Exception e)
                {
                    // „unsupported” (starsza wersja) i „disabled” (wyłączone po drugiej stronie) to nie błąd.
                    if (e is not FerryException { Code: "unsupported" or "disabled" or "paused" })
                        WindowsH264.Log($"Pliki w schowku do {peer.Name}: {e.Message}");
                }
            }
        });
    }

    private sealed record StoredClip(string Text, string? From, DateTime Date);

    private void LoadClipHistory()
    {
        if (!Settings.KeepClipHistory) return;
        try
        {
            if (!File.Exists(ClipHistoryFile)) return;
            var items = JsonSerializer.Deserialize<List<StoredClip>>(File.ReadAllText(ClipHistoryFile)) ?? [];
            foreach (var item in items.Take(HistoryLimit))
                History.Add(new ClipItemVM(ClipboardContent.FromText(item.Text), item.From, item.Date));
            Raise(nameof(HasHistory));
        }
        catch (Exception) { } // uszkodzony plik — zaczynamy od pustej historii
    }

    /// <summary>Tylko tekst (bez formatowania i obrazków) — w %APPDATA%\Ferry, czyli w profilu użytkownika.</summary>
    private void SaveClipHistory()
    {
        try
        {
            var items = History.Where(h => h.Content.Text != null).Select(h => new StoredClip(h.Content.Text!, h.From, h.Date)).ToList();
            Directory.CreateDirectory(Settings.Folder);
            File.WriteAllText(ClipHistoryFile, JsonSerializer.Serialize(items));
        }
        catch (Exception) { }
    }
}
