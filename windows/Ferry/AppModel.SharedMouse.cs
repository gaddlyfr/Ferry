using System.Windows.Threading;
using Ferry.Core;

namespace Ferry;

/// <summary>Wspólna mysz i klawiatura (część AppModel) — jak FerryModel+Screen.swift na Macu 2.3: kilka komputerów
/// przy różnych krawędziach, szybkość, docisk do krawędzi, martwe rogi, skróty i blokada kursora.</summary>
public sealed partial class AppModel
{
    private DispatcherTimer? _sharedRefresh;

    /// <summary>Komputery wspólnej myszy (kolejność = pierwszeństwo przy wspólnej krawędzi).</summary>
    public IReadOnlyList<string> SharedPeerIds => Settings.KvmPeerIds;

    public bool IsSharing(string id) => Settings.KvmPeerIds.Contains(id);

    /// <summary>Włącza / wyłącza wspólną mysz z komputerem; nowy dostaje pierwszą wolną krawędź pulpitu.</summary>
    public void SetSharing(string id, bool on)
    {
        if (on)
        {
            if (Settings.KvmPeerIds.Contains(id)) return;
            if (!Settings.KvmEdges.ContainsKey(id) && !Settings.KvmLayouts.ContainsKey(id))
            {
                var used = Settings.KvmPeerIds.Select(SharedEdge).ToHashSet();
                Settings.KvmEdges[id] = new[] { "right", "left", "top", "bottom" }.FirstOrDefault(e => !used.Contains(e)) ?? "right";
            }
            Settings.KvmPeerIds.Add(id);
        }
        else
        {
            if (!Settings.KvmPeerIds.Remove(id)) return;
            if (Settings.KvmPeerIds.Count == 0) SharedStatus = "";
        }
        Settings.Save();
        UpdateSharedMouse();
        Raise(nameof(SharedPeerIds));
    }

    /// <summary>Krawędź pulpitu dla komputera (left/right/top/bottom): z układu ekranów, zapisana albo prawa.</summary>
    public string SharedEdge(string id) =>
        Settings.KvmLayouts.TryGetValue(id, out var layout) ? layout.Edge.Name() : Settings.KvmEdges.GetValueOrDefault(id) ?? "right";

    /// <summary>Inna krawędź całego pulpitu — własny układ ekranów przestaje obowiązywać.</summary>
    public void SetSharedEdge(string id, string edge)
    {
        Settings.KvmLayouts.Remove(id);
        Settings.KvmEdges[id] = edge;
        Settings.Save();
        RefreshSharedLayouts();
    }

    /// <summary>Monitory tego komputera w pikselach pulpitu.</summary>
    public static List<Box> MonitorBoxes() =>
        System.Windows.Forms.Screen.AllScreens.Select(s => new Box(s.Bounds.X, s.Bounds.Y, s.Bounds.Width, s.Bounds.Height)).ToList();

    /// <summary>Zapisany układ, jeśli pasuje do obecnych monitorów; inaczej cała krawędź pulpitu (jak przed 1.4).</summary>
    public KvmLayout CurrentKvmLayout(string id)
    {
        var monitors = MonitorBoxes();
        if (Settings.KvmLayouts.TryGetValue(id, out var saved) && monitors.Contains(saved.Monitor) && !monitors.Any(m => m.Overlaps(saved.Remote)))
            return saved;
        var d = Win32.Desktop;
        return KvmLayout.Whole(new Box(d.X, d.Y, d.Width, d.Height), ScreenEdges.Parse(SharedEdge(id)) ?? ScreenEdge.Right);
    }

    public bool HasCustomKvmLayout(string id) =>
        Settings.KvmLayouts.TryGetValue(id, out var saved) && CurrentKvmLayout(id) == saved;

    public void SaveKvmLayout(string id, KvmLayout? layout)
    {
        if (layout != null)
        {
            Settings.KvmLayouts[id] = layout;
            Settings.KvmEdges[id] = layout.Edge.Name();
        }
        else
        {
            Settings.KvmLayouts.Remove(id);
        }
        Settings.Save();
        RefreshSharedLayouts();
    }

    /// <summary>Prostokąty pozostałych komputerów wspólnej myszy (edytor układu nie kładzie na nich kolejnego).</summary>
    public List<Box> OtherSharedRemotes(string id) =>
        Settings.KvmPeerIds.Where(other => other != id).Select(other => CurrentKvmLayout(other).Remote).ToList();

    /// <summary>„Po prawej od monitora głównego” — opis w ustawieniach.</summary>
    public string KvmLayoutText(string id)
    {
        var layout = CurrentKvmLayout(id);
        var side = layout.Edge switch { ScreenEdge.Left => "Po lewej", ScreenEdge.Right => "Po prawej", ScreenEdge.Top => "Nad", _ => "Pod" };
        if (!HasCustomKvmLayout(id)) return $"{side} od całego pulpitu";
        var monitors = MonitorBoxes();
        var primary = System.Windows.Forms.Screen.PrimaryScreen!.Bounds;
        var name = layout.Monitor == new Box(primary.X, primary.Y, primary.Width, primary.Height) ? "monitora głównego" : "monitora bocznego";
        return monitors.Count == 1 ? $"{side} od ekranu" : $"{side} od {name}";
    }

    /// <summary>Ekrany drugiego komputera (od 1.8.7 z położeniem) — do edytora układu; null = nie wiadomo.</summary>
    public async Task<List<DisplayInfo>?> RemoteDisplaysAsync(DeviceVM device)
    {
        if (Address(device) is not { } a) return null;
        try
        {
            var list = await Task.Run(() => Node.GetDisplaysAsync(a.Item1, a.Item2, a.Item3));
            return list.Count > 0 ? list.ToList() : null;
        }
        catch (Exception) { return null; }
    }

    // ------------------------------------------------------------------ ustawienia wspólnej myszy

    /// <summary>Szybkość kursora na drugim komputerze (mnożnik ruchu).</summary>
    public double SharedSpeed
    {
        get => Settings.KvmSpeed;
        set
        {
            Settings.KvmSpeed = Math.Round(Math.Clamp(value, SharedMouseController.Options.MinSpeed, SharedMouseController.Options.MaxSpeed), 1);
            Settings.Save();
            ApplySharedOptions();
            Raise(nameof(SharedSpeed), nameof(SharedSpeedText));
        }
    }

    public string SharedSpeedText => $"{Settings.KvmSpeed:0.0}×";

    /// <summary>Ochrona przed przypadkowym przejściem: „dociśnięcie” do krawędzi w sekundach (0 = od razu).</summary>
    public double SharedEdgeDelay
    {
        get => Settings.KvmEdgeDelay;
        set { Settings.KvmEdgeDelay = value; Settings.Save(); ApplySharedOptions(); Raise(nameof(SharedEdgeDelay)); }
    }

    /// <summary>Bez przejścia przy rogach monitora.</summary>
    public bool SharedDeadCorners
    {
        get => Settings.KvmDeadCorners;
        set { Settings.KvmDeadCorners = value; Settings.Save(); ApplySharedOptions(); Raise(nameof(SharedDeadCorners)); }
    }

    /// <summary>Skróty Ctrl+Alt+K (przełącz komputer) i Ctrl+Alt+L (zablokuj kursor na tym komputerze).</summary>
    public bool SharedHotkeys
    {
        get => Settings.KvmHotkeys;
        set { Settings.KvmHotkeys = value; Settings.Save(); ApplySharedOptions(); Raise(nameof(SharedHotkeys)); }
    }

    /// <summary>Pierścień wokół kursora po przejściu wspólnej myszy.</summary>
    public bool SharedHighlight
    {
        get => Settings.KvmHighlight;
        set { Settings.KvmHighlight = value; Settings.Save(); Raise(nameof(SharedHighlight)); }
    }

    /// <summary>Kursor zablokowany na tym komputerze (Ctrl+Alt+L albo przełącznik) — nie wyjeżdża przez krawędź. Nie zapamiętywane.</summary>
    public bool SharedLocked
    {
        get => SharedMouse.Locked;
        set { SharedMouse.Locked = value; Raise(nameof(SharedLocked)); }
    }

    private void ApplySharedOptions() =>
        SharedMouse.Settings = new SharedMouseController.Options(Settings.KvmSpeed, Settings.KvmEdgeDelay, Settings.KvmDeadCorners, Settings.KvmHotkeys);

    // ------------------------------------------------------------------ podłączenie

    /// <summary>Przed 2.3 jeden komputer: KvmPeerId, KvmEdge, KvmLayout — przenoszone do list.</summary>
    private void MigrateLegacyKvm()
    {
        if (Settings.KvmPeerId is not { } legacy) return;
        if (!Settings.KvmPeerIds.Contains(legacy)) Settings.KvmPeerIds.Add(legacy);
        Settings.KvmEdges.TryAdd(legacy, Settings.KvmEdge);
        if (Settings.KvmLayout is { } layout) Settings.KvmLayouts.TryAdd(legacy, layout);
        Settings.KvmPeerId = null;
        Settings.KvmLayout = null;
        Settings.Save();
    }

    private void SetupSharedMouse()
    {
        MigrateLegacyKvm();
        SharedMouse.Node = Node;
        SharedMouse.Target = SharedTarget;
        SharedMouse.Changed += name => _ui.BeginInvoke(() =>
            SharedStatus = name == null ? "" : $"Mysz i klawiatura sterują: {name} (Ctrl+Alt+Esc — powrót)");
        SharedMouse.Failed += message => _ui.BeginInvoke(() => SharedStatus = message);
        SharedMouse.LockChanged += _ => _ui.BeginInvoke(() => Raise(nameof(SharedLocked)));
        SharedMouse.Returned += FlashCursor;
        Injector.Entered = FlashCursor;
        // Blokada ekranu albo uśpienie: kursor wraca w obie strony (nie zostaje „uwięziony” po drugiej stronie).
        Microsoft.Win32.SystemEvents.SessionSwitch += (_, e) =>
        {
            if (e.Reason is Microsoft.Win32.SessionSwitchReason.SessionLock or Microsoft.Win32.SessionSwitchReason.ConsoleDisconnect
                or Microsoft.Win32.SessionSwitchReason.RemoteConnect)
                ReturnCursorForLock();
        };
        Microsoft.Win32.SystemEvents.PowerModeChanged += (_, e) =>
        {
            if (e.Mode == Microsoft.Win32.PowerModes.Suspend) ReturnCursorForLock();
        };
        ApplySharedOptions();
        // Wątek haka czyta tylko kopię układów: odświeżana co sekundę (urządzenia wchodzą i wychodzą z sieci) i po zmianie monitorów.
        _sharedRefresh = new DispatcherTimer(DispatcherPriority.Background, _ui) { Interval = TimeSpan.FromSeconds(1) };
        _sharedRefresh.Tick += (_, _) => RefreshSharedLayouts();
        _sharedRefresh.Start();
        Microsoft.Win32.SystemEvents.DisplaySettingsChanged += (_, _) => _ui.BeginInvoke(RefreshSharedLayouts);
        UpdateSharedMouse();
    }

    private void FlashCursor(int x, int y) => _ui.BeginInvoke(() => { if (Settings.KvmHighlight) CursorRing.Flash(x, y); });

    /// <summary>Ekran zablokowany / uśpiony: wspólna mysz oddaje kursor w obie strony.</summary>
    public void ReturnCursorForLock()
    {
        SharedMouse.ReleaseForLock();
        Injector.LeaveShared();
    }

    /// <summary>Komputer wspólnej myszy, jeśli jest w sieci (adres + układ). Wątek UI.</summary>
    private (PairedPeer Peer, string Host, int Port, KvmLayout Layout)? SharedTarget(string id)
    {
        if (!Settings.KvmPeerIds.Contains(id)) return null;
        var device = Devices.FirstOrDefault(d => d.Id == id && d.Online);
        if (device == null || Address(device) is not { } a) return null;
        return (a.Item1, a.Item2, a.Item3, CurrentKvmLayout(id));
    }

    /// <summary>Kopia układów komputerów, które są teraz w sieci, dla wątku haka.</summary>
    private void RefreshSharedLayouts()
    {
        var online = Devices.Where(d => d.Online).Select(d => d.Id).ToHashSet();
        SharedMouse.SetLayouts(Settings.KvmPeerIds.Where(online.Contains).Select(id => (id, CurrentKvmLayout(id))).ToList());
    }

    public void UpdateSharedMouse()
    {
        RefreshSharedLayouts();
        if (Settings.KvmPeerIds.Count == 0) SharedMouse.Stop(); else SharedMouse.Start();
    }
}
