using System.Collections.ObjectModel;
using System.ComponentModel;
using System.IO;
using System.Runtime.CompilerServices;
using System.Windows;
using System.Windows.Threading;
using Ferry.Core;

namespace Ferry;

public abstract class Observable : INotifyPropertyChanged
{
    public event PropertyChangedEventHandler? PropertyChanged;

    protected bool Set<T>(ref T field, T value, [CallerMemberName] string? name = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value)) return false;
        field = value;
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
        return true;
    }

    protected void Raise(params string[] names)
    {
        foreach (var name in names) PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
    }
}

/// <summary>Urządzenie na liście: sparowane i/lub widoczne w sieci.</summary>
public sealed class DeviceVM(string id) : Observable
{
    private string _name = "", _platform = "mac", _error = "";
    private bool _paired, _online, _busy;
    private string? _host;
    private int? _port;

    public string Id { get; } = id;
    public string Name { get => _name; set => Set(ref _name, value); }
    public string Platform { get => _platform; set { if (Set(ref _platform, value)) Raise(nameof(Glyph)); } }
    public bool Paired { get => _paired; set { if (Set(ref _paired, value)) Raise(nameof(Status), nameof(NotPaired)); } }
    public bool NotPaired => !_paired;
    public bool Online { get => _online; set { if (Set(ref _online, value)) Raise(nameof(Status)); } }
    public string? Host { get => _host; set { if (Set(ref _host, value)) Raise(nameof(Status)); } }
    public int? Port { get => _port; set => Set(ref _port, value); }
    public bool Busy { get => _busy; set => Set(ref _busy, value); }
    public string Error { get => _error; set { if (Set(ref _error, value)) Raise(nameof(HasError)); } }
    public bool HasError => _error.Length > 0;

    /// <summary>Laptop (Mac) albo komputer stacjonarny (Windows) — Segoe Fluent Icons.</summary>
    public string Glyph => _platform == "windows" ? "" : "";

    private bool _direct;
    private bool _unreachable;
    /// <summary>Widać go w sieci, ale ostatnie połączenie nie wyszło pod żadnym znanym adresem.</summary>
    public bool Unreachable { get => _unreachable; set { if (Set(ref _unreachable, value)) Raise(nameof(Status)); } }
    private string _advice = "";
    /// <summary>Co sprawdzić, gdy <see cref="Unreachable"/> (zapora, izolacja Wi-Fi, VPN).</summary>
    public string Advice { get => _advice; set { if (Set(ref _advice, value)) Raise(nameof(Status)); } }
    private string? _manualHost;

    /// <summary>Osiągalne po adresie (bez rozgłoszeń — np. Tailscale/VPN).</summary>
    public bool Direct { get => _direct; set { if (Set(ref _direct, value)) Raise(nameof(Status)); } }
    /// <summary>Stały adres ustawiony ręcznie.</summary>
    public string? ManualHost { get => _manualHost; set => Set(ref _manualHost, value); }

    private string _queued = "";
    /// <summary>„W kolejce: 3 pliki…” — pliki czekające, aż urządzenie pojawi się w sieci.</summary>
    public string QueuedText { get => _queued; set { if (Set(ref _queued, value)) Raise(nameof(HasQueued)); } }
    public bool HasQueued => _queued.Length > 0;

    private bool _acceptsGuests;
    /// <summary>Niesparowane urządzenie z włączonym trybem gościa — można mu wysłać pliki bez parowania.</summary>
    public bool AcceptsGuests { get => _acceptsGuests; set { if (Set(ref _acceptsGuests, value)) Raise(nameof(Status)); } }

    private string _statusLine = "";
    /// <summary>Stan drugiego komputera: „82% · CPU 12% · RAM 61% · 120 GB wolne · 3 h”.</summary>
    public string StatusLine { get => _statusLine; set { if (Set(ref _statusLine, value)) Raise(nameof(HasStatusLine)); } }
    public bool HasStatusLine => _statusLine.Length > 0;
    private bool _lowBattery;
    public bool LowBattery { get => _lowBattery; set => Set(ref _lowBattery, value); }

    private bool _nearby, _disconnected, _pausedByPeer, _peerQuit, _autoConnect = true;
    /// <summary>Widać go w sieci (rozgłoszenia albo po adresie) — niezależnie od rozłączenia.</summary>
    public bool Nearby { get => _nearby; set { if (Set(ref _nearby, value)) Raise(nameof(Status)); } }
    /// <summary>Rozłączony (sparowany, ale nic z nim nie wymieniamy) — wtedy <see cref="Online"/> jest false.</summary>
    public bool Disconnected { get => _disconnected; set { if (Set(ref _disconnected, value)) Raise(nameof(Status), nameof(CanConnect), nameof(CanDisconnect)); } }
    /// <summary>Druga strona rozłączyła ten komputer.</summary>
    public bool PausedByPeer { get => _pausedByPeer; set { if (Set(ref _pausedByPeer, value)) Raise(nameof(Status)); } }
    /// <summary>…bo zamknęła Ferry (wróci samo, gdy go uruchomi, jeśli obie strony łączą się automatycznie).</summary>
    public bool PeerQuit { get => _peerQuit; set { if (Set(ref _peerQuit, value)) Raise(nameof(Status)); } }
    public bool AutoConnect { get => _autoConnect; set => Set(ref _autoConnect, value); }
    public bool CanConnect => _paired && _disconnected;
    public bool CanDisconnect => _paired && !_disconnected;

    public string Status =>
        _disconnected && _peerQuit ? "Ferry wyłączony na drugim komputerze"
        : _disconnected && _pausedByPeer ? "Rozłączony przez drugi komputer"
        : _disconnected ? (_nearby ? "Rozłączony · w sieci" : "Rozłączony")
        : !_paired && _acceptsGuests ? "W pobliżu · przyjmuje pliki od gości"
        : !_paired ? "W pobliżu · niesparowane"
        : _online && _unreachable ? $"W sieci, ale nie można się połączyć — {_advice}"
        : _online ? (_host != null ? $"{(_direct ? "Po adresie" : "W sieci")} · {_host}" : "W sieci")
        : "Poza siecią";
}

/// <summary>Przesyłanie z postępem.</summary>
public sealed class TransferVM(Guid id, string peerName, bool incoming) : Observable
{
    private double _speed;
    private int _retry;
    private (DateTime At, long Bytes)? _sample;

    /// <summary>Wygładzona prędkość (bajty/s) — liczba nie skacze.</summary>
    public double Speed { get => _speed; private set { if (Set(ref _speed, value)) Raise(nameof(SpeedText)); } }
    public int Retry { get => _retry; set { if (Set(ref _retry, value)) Raise(nameof(SpeedText)); } }

    public string SpeedText
    {
        get
        {
            if (_retry > 0 && Running) return $"Połączenie przerwane — próba {_retry + 1}…";
            if (_speed < 1) return "";
            var text = $"{FormatBytes((long)_speed)}/s";
            if (_total > _done) text += $" · zostało {FormatDuration((_total - _done) / _speed)}";
            return text;
        }
    }

    public void Update(long bytes, DateTime? now = null)
    {
        var at = now ?? DateTime.UtcNow;
        if (_sample is { } s && (at - s.At).TotalSeconds >= 0.25 && bytes >= s.Bytes)
        {
            var instant = (bytes - s.Bytes) / (at - s.At).TotalSeconds;
            Speed = _speed == 0 ? instant : _speed * 0.7 + instant * 0.3;
            _sample = (at, bytes);
        }
        else if (_sample == null || bytes < _sample.Value.Bytes)
        {
            _sample = (at, bytes);
        }
        Done = bytes;
        Raise(nameof(SpeedText));
    }

    public static string FormatDuration(double seconds) => seconds switch
    {
        < 60 => $"{Math.Ceiling(seconds)} s",
        < 3600 => $"{Math.Ceiling(seconds / 60)} min",
        _ => $"{seconds / 3600:0.#} h",
    };

    private int _files;
    private long _total, _done;
    private string _state = "running", _error = "";

    public Guid Id { get; } = id;
    public bool Incoming { get; } = incoming;
    public string Glyph => Incoming ? "" : ""; // pobieranie / wysyłanie
    public List<string> Paths { get; set; } = [];
    public string? PeerId { get; set; }
    public string? GroupId { get; set; }
    public DateTime Date { get; } = DateTime.Now;

    public string Title => $"{(Incoming ? "Od" : "Do")}: {peerName} · {PluralFiles(_files)}";
    public int Files { get => _files; set { if (Set(ref _files, value)) Raise(nameof(Title)); } }
    public long Total { get => _total; set { if (Set(ref _total, value)) Raise(nameof(Progress), nameof(Detail)); } }
    public long Done { get => _done; set { if (Set(ref _done, value)) Raise(nameof(Progress)); } }
    public double Progress => _total > 0 ? Math.Min(100, 100.0 * _done / _total) : (Running ? 0 : 100);
    public string State { get => _state; set { if (Set(ref _state, value)) Raise(nameof(Running), nameof(Finished), nameof(Failed), nameof(CanReveal)); } }
    public bool Running => _state == "running";
    public bool Finished => _state == "done";
    public bool Failed => _state == "failed";
    public bool CanReveal => Finished && Incoming;
    public string Error { get => _error; set => Set(ref _error, value); }
    public string Detail => $"{FormatBytes(_total)} · {Date:HH:mm}";

    public static string PluralFiles(int n)
    {
        if (n == 1) return "1 plik";
        int last = n % 10, lastTwo = n % 100;
        return last is >= 2 and <= 4 && lastTwo is < 12 or > 14 ? $"{n} pliki" : $"{n} plików";
    }

    public static string FormatBytes(long bytes) => bytes switch
    {
        < 1024 => $"{bytes} B",
        < 1024 * 1024 => $"{bytes / 1024.0:0.#} KB",
        < 1024L * 1024 * 1024 => $"{bytes / 1048576.0:0.#} MB",
        _ => $"{bytes / 1073741824.0:0.##} GB",
    };
}

/// <summary>Stan aplikacji: sieć, urządzenia, przesyłanie, schowek. Zdarzenia sieci trafiają na wątek interfejsu.</summary>
public sealed partial class AppModel : Observable, IFerryHost, IDisposable
{
    public static readonly TimeSpan OnlineWindow = TimeSpan.FromSeconds(15);

    public Settings Settings { get; }
    public PeerStore Store { get; }
    public FerryNode Node { get; }
    public string Downloads { get; }
    public ObservableCollection<DeviceVM> Devices { get; } = [];
    public ObservableCollection<TransferVM> Transfers { get; } = [];
    public ClipboardWatcher Clipboard { get; } = new();
    /// <summary>Ostatnie 20 wpisów schowka z obu komputerów (tylko w pamięci).</summary>
    public ObservableCollection<ClipItemVM> History { get; } = [];
    public const int HistoryLimit = 20;

    private readonly Dispatcher _ui = Application.Current.Dispatcher;
    private readonly Dictionary<string, Beacon> _beacons = new();
    private Discovery? _discovery;
    private readonly DispatcherTimer _tick;
    private string _pairingError = "", _startError = "", _lastClipboard = "";
    private List<string> _pendingFiles = [];

    /// <summary>Okno parowania jest pokazywane przez App (zdarzenie z kodem).</summary>
    public event Func<PairingRequest, Task<bool>>? PairingRequested;
    public event Action<string>? PairingFinished;
    public event Action<string, string, string?>? Notify;

    public AppModel()
    {
        Settings = Settings.Load();
        Store = new PeerStore(Settings.Folder);
        LoadDisconnected();
        Downloads = Path.Combine(KnownFolders.DownloadsFolder, "Ferry");
        var name = Settings.DeviceName.Length > 64 ? Settings.DeviceName[..64] : Settings.DeviceName;
        // H.264 tylko, gdy Media Foundation umie kodować i dekodować (inaczej podgląd w JPEG).
        var caps = WindowsH264.Available ? Caps.All.Append(Caps.H264).ToHashSet() : Caps.All;
        Node = new FerryNode(new LocalIdentity(Settings.DeviceId, name) { Caps = caps }, Store, Downloads, this);
        FerryNode.Log = WindowsH264.Log;
        Clipboard.Copied += content =>
        {
            Remember(content, null);
            BroadcastClipboard(content);
        };
        Store.Changed += () => _ui.BeginInvoke(Refresh);
        _tick = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
        _tick.Tick += (_, _) =>
        {
            Node.EnsureListening();
            ProbeUnheard();
            Refresh();
            AutoResumeTick();
            GroupsTick();
            PollStatus();
            Raise(nameof(GuestActive), nameof(GuestInactive), nameof(GuestStatus));
        };
        // Po wybudzeniu i zmianie sieci: nasłuch sprawdzony od razu, rozgłoszenie i sprawdzenie niesłyszanych komputerów.
        Microsoft.Win32.SystemEvents.PowerModeChanged += (_, e) =>
        {
            if (e.Mode == Microsoft.Win32.PowerModes.Resume) _ui.BeginInvoke(RecoverConnectivity);
        };
        System.Net.NetworkInformation.NetworkChange.NetworkAddressChanged += (_, _) => _ui.BeginInvoke(RecoverConnectivity);
        Trash.Mover = RecycleBin.Move;
        SyncRoot = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Ferry Sync");
        _syncTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(5) };
        _syncTimer.Tick += (_, _) => SyncTick();
    }

    public void Start()
    {
        SetupGroups();
        MigrateLegacySync();
        try
        {
            Node.Start();
        }
        catch (Exception)
        {
            StartError = $"Nie udało się otworzyć portu {FerryNode.DefaultPort}. Inny program go używa?";
            return;
        }
        try
        {
            _discovery = new Discovery(Node.Identity, Node.Port, b => _ui.BeginInvoke(() => Heard(b)));
            _discovery.Guest = () => GuestActive;
            _discovery.Groups = AdvertisedGroups;
            _discovery.Start();
        }
        catch (Exception)
        {
            StartError = "Wykrywanie w sieci nie działa (port UDP 47801 zajęty). Możesz połączyć się po adresie IP.";
        }
        Clipboard.Enabled = Settings.ClipboardSync;
        FileReceiver.RemoveStalePartials(Downloads);
        _syncTimer.Start();
        SetupRemote();
        Node.StatusProvider = () => Settings.ShareStatus ? SystemStatus.Read() : null;
        Node.GuestAllowed = () => GuestActive;
        Node.DragReceived += (batch, paths) => _ui.BeginInvoke(() => DropDragged(batch, paths));
        CleanupDragFolders();
        UpdateClipboardPull();
        _tick.Start();
        Refresh();
    }

    // ------------------------------------------------------------------ właściwości dla interfejsu

    public string PairingError { get => _pairingError; set { if (Set(ref _pairingError, value)) Raise(nameof(HasPairingError)); } }
    public bool HasPairingError => _pairingError.Length > 0;
    public string StartError { get => _startError; set { if (Set(ref _startError, value)) Raise(nameof(HasStartError)); } }
    public bool HasStartError => _startError.Length > 0;
    public string LastClipboard { get => _lastClipboard; set { if (Set(ref _lastClipboard, value)) Raise(nameof(HasLastClipboard)); } }
    public bool HasLastClipboard => _lastClipboard.Length > 0;
    public bool NoDevices => Devices.Count == 0;
    public bool HasTransfers => Transfers.Count > 0;
    public string DeviceName => Node.Identity.Name;
    public IEnumerable<string> LocalAddresses => Discovery.LocalAddresses();

    /// <summary>Pliki z „Wyślij do”, gdy jest kilka komputerów do wyboru.</summary>
    public List<string> PendingFiles
    {
        get => _pendingFiles;
        set { _pendingFiles = value; Raise(nameof(PendingFiles), nameof(HasPendingFiles), nameof(PendingText)); }
    }
    public bool HasPendingFiles => _pendingFiles.Count > 0;
    public string PendingText => $"Wybierz komputer dla: {TransferVM.PluralFiles(_pendingFiles.Count)}";

    public bool ClipboardSync
    {
        get => Settings.ClipboardSync;
        set
        {
            if (Settings.ClipboardSync == value) return;
            Settings.ClipboardSync = value;
            Settings.Save();
            Clipboard.Enabled = value;
            Raise(nameof(ClipboardSync));
        }
    }

    public bool ReceiveFiles
    {
        get => Settings.ReceiveFiles;
        set { Settings.ReceiveFiles = value; Settings.Save(); Raise(nameof(ReceiveFiles)); }
    }

    public bool OpenFolderAfterReceive
    {
        get => Settings.OpenFolderAfterReceive;
        set { Settings.OpenFolderAfterReceive = value; Settings.Save(); Raise(nameof(OpenFolderAfterReceive)); }
    }

    // ------------------------------------------------------------------ urządzenia

    private void Heard(Beacon beacon)
    {
        _beacons[beacon.Id] = beacon;
        if (Store.Get(beacon.Id) != null)
        {
            Store.Touch(beacon.Id, beacon.Name, beacon.Host, beacon.Port);
            Node.Addresses.Note(beacon.Id, beacon.Host, beacon.Port, PeerAddresses.Source.Beacon);
        }
        Refresh();
    }

    /// <summary>Aktualizuje listę w miejscu (bez przebudowy — zostają zaznaczenia i przewinięcie).</summary>
    public void Refresh()
    {
        var now = DateTime.UtcNow;
        foreach (var id in _beacons.Where(b => now - b.Value.Seen > TimeSpan.FromMinutes(1)).Select(b => b.Key).ToList()) _beacons.Remove(id);
        var wanted = new List<DeviceVM>();
        foreach (var peer in Store.All)
        {
            var vm = Devices.FirstOrDefault(d => d.Id == peer.Id) ?? new DeviceVM(peer.Id);
            _beacons.TryGetValue(peer.Id, out var beacon);
            var heard = beacon != null && now - beacon.Seen < OnlineWindow;
            var reached = !heard && _reached.TryGetValue(peer.Id, out var r) && now - r.At < ReachWindow ? r : default;
            vm.Name = beacon?.Name ?? peer.Name;
            vm.Platform = peer.Platform;
            vm.Paired = true;
            vm.Nearby = heard || reached.Host != null;
            var state = ConnectionState(peer.Id);
            vm.Disconnected = state.Disconnected;
            vm.PausedByPeer = state.PausedByPeer;
            vm.PeerQuit = state.Quit;
            vm.AutoConnect = state.AutoConnect;
            // Rozłączony: nic z nim nie wymieniamy (schowek, Sync, stan, wspólna mysz; pliki do kolejki).
            vm.Online = vm.Nearby && !vm.Disconnected;
            vm.Direct = !heard && reached.Host != null;
            vm.Unreachable = vm.Online && Node.Addresses.IsUnreachable(peer.Id);
            vm.Advice = vm.Unreachable ? ConnectAdvice.For(Node.Addresses.FailureReason(peer.Id) ?? ConnectFailure.Other) : "";
            vm.ManualHost = peer.ManualHost;
            vm.Host = heard ? beacon!.Host : reached.Host ?? peer.ManualHost ?? peer.LastHost;
            vm.Port = heard ? beacon!.Port : reached.Host != null ? reached.Port : peer.ManualHost != null ? peer.ManualPort : peer.LastPort;
            wanted.Add(vm);
        }
        foreach (var beacon in _beacons.Values.Where(b => now - b.Seen < OnlineWindow && wanted.All(w => w.Id != b.Id)))
        {
            var vm = Devices.FirstOrDefault(d => d.Id == beacon.Id) ?? new DeviceVM(beacon.Id);
            vm.Name = beacon.Name;
            vm.Platform = beacon.Platform;
            vm.Paired = false;
            vm.Nearby = true;
            vm.Disconnected = false;
            vm.Online = true;
            vm.Host = beacon.Host;
            vm.Port = beacon.Port;
            vm.AcceptsGuests = beacon.Guest;
            wanted.Add(vm);
        }
        var ordered = wanted.OrderByDescending(d => d.Paired).ThenByDescending(d => d.Online)
            .ThenBy(d => d.Name, StringComparer.CurrentCultureIgnoreCase).ToList();
        for (int i = Devices.Count - 1; i >= 0; i--)
            if (!ordered.Contains(Devices[i])) Devices.RemoveAt(i);
        for (int i = 0; i < ordered.Count; i++)
        {
            int at = Devices.IndexOf(ordered[i]);
            if (at < 0) Devices.Insert(i, ordered[i]);
            else if (at != i) Devices.Move(at, i);
        }
        foreach (var device in Devices.Where(d => d.Paired))
        {
            UpdateQueued(device);
            FlushQueue(device);
        }
        Raise(nameof(NoDevices), nameof(SyncTitle));
    }

    public List<DeviceVM> OnlinePaired => Devices.Where(d => d.Paired && d.Online).ToList();

    // ------------------------------------------------------------------ urządzenia po adresie (Tailscale, VPN, inna podsieć)

    /// <summary>Jak długo urządzenie osiągnięte po adresie liczy się jako „w sieci”.</summary>
    public static readonly TimeSpan ReachWindow = TimeSpan.FromSeconds(25);
    private readonly Dictionary<string, (string? Host, int Port, DateTime At)> _reached = new();
    private readonly HashSet<string> _probing = [];
    private DateTime _lastProbe = DateTime.MinValue;

    /// <summary>Sparowane urządzenia, których nie słychać w rozgłoszeniach, sprawdzane połączeniem pod stałym i ostatnim adresem.</summary>
    private void ProbeUnheard()
    {
        if (DateTime.UtcNow - _lastProbe < TimeSpan.FromSeconds(10)) return;
        _lastProbe = DateTime.UtcNow;
        var now = DateTime.UtcNow;
        foreach (var peer in Store.All)
        {
            if (_beacons.TryGetValue(peer.Id, out var b) && now - b.Seen < OnlineWindow) continue;
            if (!_probing.Add(peer.Id)) continue;
            // Wszystkie znane adresy (ręczny, ostatni, przychodzące, rozgłoszenia z innych interfejsów), sprawdzone uzgadnianiem.
            var candidates = Node.Addresses.Candidates(peer.Id, null,
                    peer.ManualHost != null ? new PeerAddresses.Address(peer.ManualHost, peer.ManualPort ?? FerryNode.DefaultPort) : null,
                    peer.LastHost != null ? new PeerAddresses.Address(peer.LastHost, peer.LastPort ?? FerryNode.DefaultPort) : null)
                .Select(a => (a.Host, a.Port)).ToList();
            if (candidates.Count == 0) { _probing.Remove(peer.Id); continue; }
            _ = Task.Run(async () =>
            {
                (string Host, int Port)? found = null;
                foreach (var c in candidates.Distinct())
                {
                    if (await Node.IdentifyAsync(c.Host, c.Port) is { } who && who.Id == peer.Id) { found = c; break; }
                }
                await _ui.InvokeAsync(() =>
                {
                    _probing.Remove(peer.Id);
                    if (found is { } f) _reached[peer.Id] = (f.Host, f.Port, DateTime.UtcNow);
                    else foreach (var c in candidates) Node.Addresses.NoteFailure(peer.Id, c.Host, c.Port);
                    Refresh();
                });
            });
        }
    }

    /// <summary>Usuwa stały adres urządzenia (wraca do wykrywania w sieci lokalnej).</summary>
    public void ClearManualAddress(DeviceVM device)
    {
        Store.SetManual(device.Id, null, null);
        _reached.Remove(device.Id);
        Refresh();
    }

    public void AnnounceNow() => _discovery?.AnnounceNow();

    /// <summary>Komunikat błędu z poradą: przy braku połączenia — co sprawdzić (odmowa, brak odpowiedzi, brak trasy).</summary>
    private string Describe(Exception e, string peerId) =>
        e is FerryException { Error: FerryError.Unreachable } && Node.Addresses.FailureReason(peerId) is { } reason
            ? ConnectAdvice.For(reason) : e.Message;

    private void RecoverConnectivity()
    {
        Node.EnsureListening();
        _lastProbe = DateTime.MinValue;
        _discovery?.AnnounceNow();
        ProbeUnheard();
    }

    // ------------------------------------------------------------------ tryb gościa (pliki od niesparowanych, 10 min)

    public static readonly TimeSpan GuestDuration = TimeSpan.FromMinutes(10);
    private long _guestUntilTicks; // czytane z wątków sieci

    public bool GuestActive => DateTime.UtcNow.Ticks < Interlocked.Read(ref _guestUntilTicks);
    public bool GuestInactive => !GuestActive;

    public string GuestStatus => GuestActive
        ? $"Tryb gościa: każdy w tej sieci może wysłać Ci pliki · jeszcze {Math.Ceiling((new DateTime(Interlocked.Read(ref _guestUntilTicks), DateTimeKind.Utc) - DateTime.UtcNow).TotalMinutes)} min"
        : "";

    public void SetGuestMode(bool on)
    {
        Interlocked.Exchange(ref _guestUntilTicks, on ? DateTime.UtcNow.Add(GuestDuration).Ticks : 0);
        AnnounceNow();
        Raise(nameof(GuestActive), nameof(GuestInactive), nameof(GuestStatus));
    }

    // ------------------------------------------------------------------ stan drugiego komputera

    private readonly Dictionary<string, DateTime> _statusPolled = new();
    private readonly HashSet<string> _statusUnsupported = [], _lowBatteryWarned = [];

    public bool ShareStatus
    {
        get => Settings.ShareStatus;
        set { Settings.ShareStatus = value; Settings.Save(); Raise(nameof(ShareStatus)); }
    }

    /// <summary>Co 20 s pyta sparowane komputery w sieci o stan; ostrzega o słabej baterii.</summary>
    private void PollStatus()
    {
        var now = DateTime.UtcNow;
        foreach (var device in Devices.Where(d => d.Paired))
        {
            // Rozłączony przez drugą stronę, ale w sieci: dalej pytamy (co 20 s), żeby zauważyć ponowne połączenie.
            bool probePaused;
            lock (_connLock) probePaused = _remotePaused.Contains(device.Id) && device.Nearby;
            if (!device.Online && !probePaused)
            {
                device.StatusLine = "";
                continue;
            }
            if (_statusUnsupported.Contains(device.Id)) continue;
            if (_statusPolled.TryGetValue(device.Id, out var last) && now - last < TimeSpan.FromSeconds(20)) continue;
            if (Address(device) is not { } address) continue;
            _statusPolled[device.Id] = now;
            var (peer, host, port) = address;
            _ = Task.Run(async () =>
            {
                PeerStatus? status = null;
                bool unsupported = false, paused = false, answered = false;
                try { status = await Node.GetStatusAsync(peer, host, port); answered = true; }
                catch (FerryException e) when (e.Code == "paused") { paused = true; }
                catch (FerryException e) when (e.Error == FerryError.Remote) { unsupported = e.Code == "unsupported"; answered = !unsupported; }
                catch (Exception) { }
                await _ui.InvokeAsync(() =>
                {
                    if (paused) { NotePausedByPeer(device.Id); return; }
                    // Odpowiedział (także „disabled”) — więc nas nie rozłączył.
                    if (answered) NoteAnswered(device.Id);
                    if (unsupported) _statusUnsupported.Add(device.Id);
                    device.StatusLine = status != null ? SystemStatus.Describe(status) : "";
                    device.LowBattery = status is { Battery: < 0.15, Charging: false };
                    if (status is not { } s) return;
                    if (s is { Battery: < 0.15, Charging: false })
                    {
                        if (_lowBatteryWarned.Add(device.Id))
                            Notify?.Invoke($"{device.Name}: słaba bateria", $"Zostało {s.Battery * 100:0}% — podłącz ładowarkę.", null);
                    }
                    else if (s.Charging || s.Battery is null or > 0.2)
                    {
                        _lowBatteryWarned.Remove(device.Id);
                    }
                });
            });
        }
    }

    // ------------------------------------------------------------------ parowanie

    public void Pair(DeviceVM device)
    {
        if (device.Host != null) _ = PairAsync(device.Host, device.Port ?? FerryNode.DefaultPort);
    }

    /// <summary>„192.168.1.20” albo „192.168.1.20:47800”.</summary>
    public void Pair(string address)
    {
        var text = address.Trim();
        if (text.Length == 0) return;
        var parts = text.Split(':');
        int port = parts.Length == 2 && int.TryParse(parts[1], out var p) ? p : FerryNode.DefaultPort;
        _ = PairAsync(parts[0], port, manual: true);
    }

    /// <summary>Adres wpisany ręcznie: jeśli to już sparowane urządzenie — tylko zapamiętujemy stały adres (bez parowania).</summary>
    private async Task PairAsync(string host, int port, bool manual = false)
    {
        PairingError = "";
        try
        {
            if (manual && await Task.Run(() => Node.IdentifyAsync(host, port)) is { } known)
            {
                Store.SetManual(known.Id, host, port);
                _reached[known.Id] = (host, port, DateTime.UtcNow);
                Refresh();
                return;
            }
            var peer = await Task.Run(() => Node.PairAsync(host, port));
            if (manual) Store.SetManual(peer.Id, host, port);
        }
        catch (FerryException e) when (e.Error == FerryError.Declined)
        {
        }
        catch (FerryException e)
        {
            PairingError = e.Message;
        }
        Refresh();
    }

    /// <summary>„Zapomnij” sprząta: Sync (z bazą), wspólna mysz, kolejka, stany rozłączenia, trwające rozmowy.</summary>
    public void Forget(DeviceVM device)
    {
        SetSync(device, false);
        if (Settings.KvmPeerId == device.Id) KvmPeerId = null;
        Queue.Clear(device.Id);
        lock (_connLock)
        {
            _disconnected.Remove(device.Id);
            _remotePaused.Remove(device.Id);
            _peerQuit.Remove(device.Id);
        }
        if (Settings.AutoConnectOff.Remove(device.Id)) Settings.Save();
        Node.DropSessions(device.Id);
        foreach (var viewer in _viewers.Where(v => v.PeerId == device.Id).ToList()) viewer.Window.Close();
        Node.Addresses.Forget(device.Id);
        Store.Remove(device.Id);
        Refresh();
    }

    // ------------------------------------------------------------------ wysyłanie

    private (PairedPeer, string, int)? Address(DeviceVM device)
    {
        var peer = Store.Get(device.Id);
        return peer == null || device.Host == null ? null : (peer, device.Host, device.Port ?? FerryNode.DefaultPort);
    }

    public void SendFiles(IEnumerable<string> paths, DeviceVM device) => SendFiles(paths, device, null);

    /// <param name="group">Wysyłka do grupy (PROTOCOL 9.6) — znacznik w historii po obu stronach.</param>
    public void SendFiles(IEnumerable<string> paths, DeviceVM device, string? group)
    {
        var list = paths.ToList();
        if (list.Count == 0) return;
        // Niesparowane z trybem gościa — wysyłka bez parowania (PROTOCOL 7.4).
        if (!device.Paired)
        {
            if (!device.AcceptsGuests || device.Host == null) return;
            var guest = GuestPeer.For(device.Id, device.Name, device.Platform);
            var (gHost, gPort) = (device.Host, device.Port ?? FerryNode.DefaultPort);
            device.Error = "";
            _ = Task.Run(async () =>
            {
                try { await Node.SendFilesAsync(list, guest, gHost, gPort); }
                catch (Exception e) { await _ui.InvokeAsync(() => device.Error = e.Message); }
            });
            return;
        }
        // Poza siecią — pliki czekają w kolejce i pójdą, gdy urządzenie się pojawi.
        if (!device.Online || Address(device) is not { } address)
        {
            Enqueue(device, list);
            return;
        }
        var (peer, host, port) = address;
        device.Error = "";
        _ = Task.Run(async () =>
        {
            try { await Node.SendFilesAsync(list, peer, host, port, group: group); }
            catch (FerryException e) when (e.Error is FerryError.Unreachable or FerryError.Timeout or FerryError.ConnectionClosed)
            {
                await _ui.InvokeAsync(() => { _queueHold[device.Id] = DateTime.UtcNow.AddMinutes(1); Enqueue(device, list); });
            }
            catch (FerryException e) when (IsPaused(e))
            {
                // Druga strona nas rozłączyła — rozłączamy się też tutaj, pliki czekają na „Połącz”.
                await _ui.InvokeAsync(() => { NotePausedByPeer(device.Id); Enqueue(device, list); });
            }
            catch (Exception e) { await _ui.InvokeAsync(() => device.Error = Describe(e, device.Id)); }
        });
    }

    // ------------------------------------------------------------------ kolejka „wyślij, gdy się pojawi”

    public SendQueue Queue { get; } = new(Settings.Folder);
    private readonly Dictionary<string, DateTime> _queueHold = new();

    private void Enqueue(DeviceVM device, List<string> paths)
    {
        if (!device.Paired) return;
        var first = Queue.For(device.Id).Count == 0;
        Queue.Add(device.Id, paths);
        device.Error = "";
        UpdateQueued(device);
        if (first) Notify?.Invoke($"W kolejce do: {device.Name}", "Wyślę, gdy komputer pojawi się w sieci.", null);
    }

    private void UpdateQueued(DeviceVM device)
    {
        var count = Queue.For(device.Id).SelectMany(q => q.Paths).Distinct().Count();
        device.QueuedText = count == 0 ? "" : $"W kolejce: {TransferVM.PluralFiles(count)} · wyślę, gdy będzie w sieci";
    }

    public void CancelQueue(DeviceVM device)
    {
        Queue.Clear(device.Id);
        UpdateQueued(device);
    }

    /// <summary>Urządzenie jest w sieci — wysyłamy to, co na nie czekało.</summary>
    private void FlushQueue(DeviceVM device)
    {
        if (!device.Online || !device.Paired || Queue.For(device.Id).Count == 0) return;
        if (_queueHold.TryGetValue(device.Id, out var until) && DateTime.UtcNow < until) return; // przed chwilą się nie udało
        var paths = Queue.Take(device.Id);
        UpdateQueued(device);
        if (paths.Count > 0) SendFiles(paths, device);
    }

    /// <summary>„Wyślij do” z Eksploratora: jeden komputer w sieci → od razu; kilka → wybór w oknie.</summary>
    public bool SendFromExplorer(List<string> paths)
    {
        var targets = OnlinePaired;
        if (targets.Count == 1)
        {
            SendFiles(paths, targets[0]);
            return false;
        }
        PendingFiles = paths;
        return true;
    }

    public void SendPending(DeviceVM device)
    {
        var files = PendingFiles;
        PendingFiles = [];
        SendFiles(files, device);
    }

    public void SendClipboard(DeviceVM device)
    {
        if (ClipboardWatcher.Read() is not { } content)
        {
            device.Error = "Schowek nie zawiera tekstu ani obrazka.";
            return;
        }
        SendContent(content, device, manual: true);
    }

    private void BroadcastClipboard(ClipboardContent content)
    {
        if (!Settings.ClipboardSync) return;
        foreach (var device in OnlinePaired) SendContent(content, device, manual: false);
    }

    private void SendContent(ClipboardContent content, DeviceVM device, bool manual)
    {
        if (Address(device) is not { } address) return;
        var (peer, host, port) = address;
        device.Busy = true;
        _ = Task.Run(async () =>
        {
            string error = "";
            try
            {
                await Node.SendClipboardAsync(content, peer, host, port);
            }
            catch (FerryException e) when (IsPaused(e))
            {
                await _ui.InvokeAsync(() => NotePausedByPeer(device.Id));
            }
            catch (FerryException e) when (!manual && e.Code is "disabled" or "unsupported")
            {
                // Wyłączony wspólny schowek albo starsza wersja bez obrazków — przy automatycznym wysyłaniu to nie błąd.
            }
            catch (Exception e)
            {
                error = e.Message;
            }
            await _ui.InvokeAsync(() => { device.Busy = false; device.Error = error; });
        });
    }

    // ------------------------------------------------------------------ historia schowka

    private void Remember(ClipboardContent content, string? from)
    {
        if (History.Count > 0 && History[0].Content.Same(content)) return;
        foreach (var same in History.Where(h => h.Content.Same(content)).ToList()) History.Remove(same);
        History.Insert(0, new ClipItemVM(content, from, DateTime.Now));
        while (History.Count > HistoryLimit) History.RemoveAt(History.Count - 1);
        Raise(nameof(HasHistory));
    }

    public bool HasHistory => History.Count > 0;

    /// <summary>Kliknięcie we wpis historii: wraca do schowka (i do drugiego komputera, jeśli schowek jest wspólny).</summary>
    public void CopyFromHistory(ClipItemVM item)
    {
        Clipboard.Write(item.Content);
        Remember(item.Content, item.From);
        BroadcastClipboard(item.Content);
    }

    // ------------------------------------------------------------------ schowek na żądanie (Ctrl+Alt+V)

    public bool AllowClipboardPull
    {
        get => Settings.AllowClipboardPull;
        set { Settings.AllowClipboardPull = value; Settings.Save(); UpdateClipboardPull(); Raise(nameof(AllowClipboardPull)); }
    }

    public event Action<bool>? PasteHotkeyChanged;

    public bool PasteHotkeyEnabled
    {
        get => Settings.PasteHotkey;
        set { Settings.PasteHotkey = value; Settings.Save(); PasteHotkeyChanged?.Invoke(value); Raise(nameof(PasteHotkeyEnabled)); }
    }

    private void UpdateClipboardPull() =>
        Node.ClipboardProvider = Settings.AllowClipboardPull ? () => _ui.Invoke(ClipboardWatcher.Read) : null;

    /// <summary>Komputer, z którego wkleja Ctrl+Alt+V: ten ze wspólnej myszy, a jeśli go nie ma — jedyny sparowany w sieci.</summary>
    public DeviceVM? PasteSource()
    {
        var online = OnlinePaired;
        return online.FirstOrDefault(d => d.Id == Settings.KvmPeerId) ?? (online.Count == 1 ? online[0] : null);
    }

    /// <summary>Pobiera schowek drugiego komputera do tego; paste = od razu wkleja (Ctrl+V) w aktywnym oknie.</summary>
    public async Task<string?> PullClipboardAsync(DeviceVM device, bool paste)
    {
        if (Address(device) is not { } address) return new FerryException(FerryError.Unreachable).Message;
        var (peer, host, port) = address;
        try
        {
            var content = await Task.Run(() => Node.GetClipboardAsync(peer, host, port));
            Clipboard.Write(content);
            Remember(content, device.Name);
            LastClipboard = $"Pobrano z: {device.Name}, {DateTime.Now:HH:mm}";
            if (paste) await SendHotkey.PasteAsync();
            return null;
        }
        catch (FerryException e) when (e.Code == "disabled")
        {
            return $"{device.Name} nie pozwala pobierać schowka (ustawienia Ferry).";
        }
        catch (FerryException e) when (IsPaused(e))
        {
            NotePausedByPeer(device.Id);
            return e.Message;
        }
        catch (Exception e)
        {
            return e.Message;
        }
    }

    public void ClearHistory()
    {
        History.Clear();
        Raise(nameof(HasHistory));
    }

    public void OpenDownloads() => KnownFolders.Open(Downloads);

    public void Reveal(TransferVM transfer)
    {
        var existing = transfer.Paths.FirstOrDefault(p => File.Exists(p) || Directory.Exists(p));
        if (existing == null) OpenDownloads(); else KnownFolders.Reveal(existing);
    }

    public void ClearFinished()
    {
        foreach (var t in Transfers.Where(t => !t.Running).ToList()) Transfers.Remove(t);
        Raise(nameof(HasTransfers));
    }

    // ------------------------------------------------------------------ IFerryHost (wątki sieci)

    public async Task<bool> ConfirmPairingAsync(Hello peer, string code, bool incoming, CancellationToken cancelled)
    {
        var request = new PairingRequest(peer.Id, peer.Name, peer.Platform, code, incoming, cancelled);
        var task = await _ui.InvokeAsync(() => PairingRequested?.Invoke(request) ?? Task.FromResult(false));
        return await task;
    }

    public void PairingEnded(string peerId) => _ui.BeginInvoke(() => PairingFinished?.Invoke(peerId));

    public void Paired(PairedPeer peer) => _ui.BeginInvoke(() =>
    {
        PairingError = "";
        Refresh();
    });

    public bool ReceivedClipboard(ClipboardContent content, PairedPeer from)
    {
        if (!Settings.ClipboardSync) return false;
        _ui.Invoke(() =>
        {
            Clipboard.Write(content);
            Remember(content, from.Name);
            LastClipboard = $"Ostatnio z: {from.Name}, {DateTime.Now:HH:mm}";
        });
        return true;
    }

    public bool AcceptsFiles => Settings.ReceiveFiles;


    // ------------------------------------------------------------------ ekran i sterowanie

    public ScreenCapturer Capturer { get; } = new();
    public InputInjector Injector { get; private set; } = null!;
    public SharedMouseController SharedMouse { get; } = new();
    private readonly List<string> _remoteViewers = [];
    private string _remoteStatus = "", _sharedStatus = "";

    /// <summary>„PC ogląda ten ekran” — do paska w okienku i podpowiedzi ikony w zasobniku.</summary>
    public string RemoteStatus { get => _remoteStatus; private set { if (Set(ref _remoteStatus, value)) Raise(nameof(HasRemoteStatus)); } }
    public bool HasRemoteStatus => _remoteStatus.Length > 0;
    public string SharedStatus { get => _sharedStatus; private set { if (Set(ref _sharedStatus, value)) Raise(nameof(HasSharedStatus)); } }
    public bool HasSharedStatus => _sharedStatus.Length > 0;
    public event Action<string>? RemoteNotice;
    public event Action<bool>? HotkeyChanged;

    public bool AllowScreenView
    {
        get => Settings.AllowScreenView;
        set { Settings.AllowScreenView = value; Settings.Save(); Raise(nameof(AllowScreenView)); }
    }

    public bool AllowControl
    {
        get => Settings.AllowControl;
        set { Settings.AllowControl = value; Settings.Save(); Raise(nameof(AllowControl)); }
    }

    public bool SwapCommandControl
    {
        get => Settings.SwapCommandControl;
        set { Settings.SwapCommandControl = value; Settings.Save(); Raise(nameof(SwapCommandControl)); }
    }

    /// <summary>Wspólna mysz: komputer, którym sterujemy (null = wyłączone).</summary>
    public string? KvmPeerId
    {
        get => Settings.KvmPeerId;
        set
        {
            Settings.KvmPeerId = value;
            Settings.Save();
            UpdateSharedMouse();
            if (value == null) SharedStatus = "";
            Raise(nameof(KvmPeerId));
        }
    }

    public string KvmEdge
    {
        get => Settings.KvmEdge;
        set { Settings.KvmEdge = value; Settings.Save(); Raise(nameof(KvmEdge)); }
    }

    /// <summary>Monitory tego komputera w pikselach pulpitu.</summary>
    public static List<Box> MonitorBoxes() =>
        System.Windows.Forms.Screen.AllScreens.Select(s => new Box(s.Bounds.X, s.Bounds.Y, s.Bounds.Width, s.Bounds.Height)).ToList();

    /// <summary>Zapisany układ, jeśli pasuje do obecnych monitorów; inaczej cała krawędź pulpitu (jak przed 1.4).</summary>
    public KvmLayout CurrentKvmLayout()
    {
        var monitors = MonitorBoxes();
        if (Settings.KvmLayout is { } saved && monitors.Contains(saved.Monitor) && !monitors.Any(m => m.Overlaps(saved.Remote))) return saved;
        var d = Win32.Desktop;
        return KvmLayout.Whole(new Box(d.X, d.Y, d.Width, d.Height), ScreenEdges.Parse(Settings.KvmEdge) ?? ScreenEdge.Right);
    }

    public bool HasCustomKvmLayout => Settings.KvmLayout != null && CurrentKvmLayout() == Settings.KvmLayout;

    public void SaveKvmLayout(KvmLayout? layout)
    {
        Settings.KvmLayout = layout;
        if (layout != null) Settings.KvmEdge = layout.Edge.Name();
        Settings.Save();
        Raise(nameof(KvmEdge), nameof(HasCustomKvmLayout), nameof(KvmLayoutText));
    }

    /// <summary>„Po prawej od: Główny” — opis w ustawieniach.</summary>
    public string KvmLayoutText
    {
        get
        {
            var layout = CurrentKvmLayout();
            var side = layout.Edge switch { ScreenEdge.Left => "Po lewej", ScreenEdge.Right => "Po prawej", ScreenEdge.Top => "Nad", _ => "Pod" };
            if (!HasCustomKvmLayout) return $"{side} od całego pulpitu";
            var monitors = MonitorBoxes();
            var primary = System.Windows.Forms.Screen.PrimaryScreen!.Bounds;
            var name = layout.Monitor == new Box(primary.X, primary.Y, primary.Width, primary.Height) ? "monitora głównego" : "monitora bocznego";
            return monitors.Count == 1 ? $"{side} od ekranu" : $"{side} od {name}";
        }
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


    public bool SendHotkeyEnabled
    {
        get => Settings.SendHotkey;
        set { Settings.SendHotkey = value; Settings.Save(); HotkeyChanged?.Invoke(value); Raise(nameof(SendHotkeyEnabled)); }
    }

    /// <summary>Grupy: nadawanie ekranu grupie pozwala członkom oglądać, „pozwól sterować” — oglądać i sterować (PROTOCOL 9.8).</summary>
    public RemoteAccess? RemoteAccessFor(PairedPeer peer)
    {
        HashSet<string> streaming;
        List<string> control;
        lock (_streamingGroups) { streaming = [.. _streamingGroups]; control = [.. Settings.GroupControlIds]; }
        var group = GroupAccess(Store.Get(peer.Id)?.GroupIds ?? [], streaming, control);
        return new(Settings.AllowScreenView || group.View, Settings.AllowControl || group.Control, Capturer, Injector) { SharedBusy = SharedMouse.Busy };
    }

    private int _sharedIncoming;

    public void RemoteSession(PairedPeer peer, RemoteKind kind, bool active) => _ui.BeginInvoke(() =>
    {
        // Sterowany wspólną myszą drugiego komputera — własna wspólna mysz wstrzymana (nie przejmie kursora z powrotem).
        if (kind == RemoteKind.Shared) _sharedIncoming = Math.Max(0, _sharedIncoming + (active ? 1 : -1));
        SharedMouse.Suspended = _sharedIncoming > 0;
        if (active)
        {
            _remoteViewers.Add(peer.Name);
            RemoteNotice?.Invoke(kind == RemoteKind.Screen ? $"{peer.Name} ogląda ten ekran" : $"{peer.Name} steruje tym komputerem");
        }
        else
        {
            _remoteViewers.Remove(peer.Name);
        }
        RemoteStatus = _remoteViewers.Count == 0 ? "" : $"Połączony: {string.Join(", ", _remoteViewers.Distinct())}";
    });

    private void SetupRemote()
    {
        Injector = new InputInjector(() => Settings.SwapCommandControl, () => Capturer.CurrentBounds);
        SharedMouse.Node = Node;
        SharedMouse.Target = () =>
        {
            if (Settings.KvmPeerId is not { } id) return null;
            var device = Devices.FirstOrDefault(d => d.Id == id && d.Online);
            if (device == null || Address(device) is not { } a) return null;
            return (a.Item1, a.Item2, a.Item3, CurrentKvmLayout());
        };
        SharedMouse.Changed += name => _ui.BeginInvoke(() => SharedStatus = name == null ? "" : $"Mysz i klawiatura sterują: {name} (Ctrl+Alt+Esc — powrót)");
        SharedMouse.Failed += message => _ui.BeginInvoke(() => SharedStatus = message);
        UpdateSharedMouse();
    }

    /// <summary>Można się teraz zrestartować (aktualizacja): nic się nie przesyła, nikt nie ogląda, brak synchronizacji.</summary>
    public bool CanRestartNow => !Transfers.Any(t => t.Running) && _remoteViewers.Count == 0 && !_syncing && !SharedMouse.IsActive;

    /// <summary>Zapamiętuje ustawienia podglądu wybrane w oknie.</summary>
    public void SaveScreenSettings(ScreenSettings settings)
    {
        Settings.ScreenWidth = settings.MaxWidth;
        Settings.ScreenFps = settings.Fps;
        Settings.ScreenQuality = settings.Quality;
        Settings.ScreenDisplay = settings.Display;
        Settings.Save();
    }

    public void UpdateSharedMouse()
    {
        if (Settings.KvmPeerId == null) SharedMouse.Stop(); else SharedMouse.Start();
    }

    /// <summary>Okno z podglądem ekranu drugiego komputera.</summary>
    public void OpenScreen(DeviceVM device, bool control)
    {
        if (Address(device) is not { } address)
        {
            device.Error = new FerryException(FerryError.Unreachable).Message;
            return;
        }
        device.Error = "";
        var (peer, host, port) = address;
        _ = Task.Run(async () =>
        {
            try
            {
                var settings = new ScreenSettings(Settings.ScreenWidth, Settings.ScreenFps, Settings.ScreenQuality, Settings.ScreenDisplay).Clamped;
                var screen = await Node.OpenScreenAsync(peer, host, port, settings, control,
                    WindowsH264.Available ? ScreenCodec.H264 : ScreenCodec.Jpeg);
                await _ui.InvokeAsync(() =>
                {
                    var window = new ViewerWindow(screen, device.Name, this, settings, peer.Platform == "mac");
                    TrackViewer(device.Id, window);
                    window.Show();
                });
            }
            catch (FerryException e) when (IsPaused(e))
            {
                await _ui.InvokeAsync(() => { NotePausedByPeer(device.Id); device.Error = e.Message; });
            }
            catch (FerryException e) when (e.Code == "disabled")
            {
                await _ui.InvokeAsync(() => device.Error = "Na drugim komputerze włącz „Pozwól oglądać ekran” w ustawieniach Ferry.");
            }
            catch (Exception e)
            {
                await _ui.InvokeAsync(() => device.Error = Describe(e, device.Id));
            }
        });
    }


    public void Transfer(TransferUpdate update) => _ui.BeginInvoke(() =>
    {
        var vm = Transfers.FirstOrDefault(t => t.Id == update.Id);
        if (vm == null)
        {
            vm = new TransferVM(update.Id, update.PeerName, update.Incoming);
            Transfers.Insert(0, vm);
            while (Transfers.Count > 8) Transfers.RemoveAt(Transfers.Count - 1);
            Raise(nameof(HasTransfers));
        }
        switch (update.Phase)
        {
            case TransferPhase.Started:
                vm.Files = update.Files;
                vm.Total = update.Bytes;
                vm.PeerId = update.PeerId;
                vm.GroupId = update.GroupId;
                if (update.Paths != null) vm.Paths = update.Paths.ToList();
                break;
            case TransferPhase.Progress:
                vm.Update(update.Bytes);
                break;
            case TransferPhase.Retrying:
                vm.Retry = update.Files;
                break;
            case TransferPhase.Finished:
                vm.Paths = update.Paths?.ToList() ?? [];
                vm.Done = vm.Total;
                vm.State = "done";
                if (vm.Incoming)
                {
                    Notify?.Invoke($"Odebrano z: {update.PeerName}", string.Join(", ", vm.Paths.Select(Path.GetFileName)), vm.Paths.FirstOrDefault());
                    if (Settings.OpenFolderAfterReceive && vm.Paths.Count > 0) KnownFolders.Reveal(vm.Paths[0]);
                }
                break;
            case TransferPhase.Failed:
                vm.State = "failed";
                vm.Error = update.Error ?? "Błąd";
                break;
        }
        if (update.Phase is TransferPhase.Finished or TransferPhase.Failed)
            TransferLog.Add(new HistoryEntry(vm.Id, DateTime.UtcNow, vm.PeerId ?? update.PeerId, update.PeerName, vm.Incoming, vm.Files, vm.Total,
                vm.Paths, vm.Finished, vm.Failed ? vm.Error : null, (DateTime.Now - vm.Date).TotalSeconds) { GroupId = update.GroupId ?? vm.GroupId });
    });

    // ------------------------------------------------------------------ historia przesyłania

    public TransferHistory TransferLog { get; } = new(Settings.Folder);

    // ------------------------------------------------------------------ przeciąganie przez krawędź (odbiorca)

    [System.Runtime.InteropServices.DllImport("user32.dll")] private static extern short GetAsyncKeyState(int key);
    private readonly System.Windows.Controls.Border _dragSource = new();

    /// <summary>Pliki przeciągnięte z drugiego komputera dotarły: przeciąganie systemowe pod kursorem (upuszczenie tam, gdzie wskazuje)
    /// albo — gdy przycisk już puszczony — zwykły zapis do Pobrane\Ferry.</summary>
    private void DropDragged(string batch, IReadOnlyList<string> paths)
    {
        if (Injector.ClaimDrag(batch))
        {
            // Wstrzyknięte wciśnięcie musi już być widoczne, inaczej przeciąganie skończy się od razu.
            for (int i = 0; i < 20 && (GetAsyncKeyState(0x01) & 0x8000) == 0; i++) Thread.Sleep(10);
            var effect = DragDrop.DoDragDrop(_dragSource, new DataObject(DataFormats.FileDrop, paths.ToArray()), DragDropEffects.Copy | DragDropEffects.Move);
            if (effect != DragDropEffects.None) return;
        }
        var saved = new List<string>();
        Directory.CreateDirectory(Downloads);
        foreach (var path in paths)
        {
            try
            {
                var target = Path.Combine(Downloads, FileNames.Unique(Path.GetFileName(path), Downloads));
                if (Directory.Exists(path)) Directory.Move(path, target); else File.Move(path, target);
                saved.Add(target);
            }
            catch (Exception) { /* zostaje w folderze tymczasowym */ }
        }
        if (saved.Count > 0) Notify?.Invoke("Przeciągnięte pliki zapisane", $"{string.Join(", ", saved.Select(Path.GetFileName))} → Pobrane\\Ferry", saved[0]);
    }

    /// <summary>Foldery tymczasowe przeciągania starsze niż dzień (Eksplorator kopiuje po upuszczeniu — nie kasujemy od razu).</summary>
    private static void CleanupDragFolders()
    {
        try
        {
            if (!Directory.Exists(FerryNode.DragRoot)) return;
            foreach (var dir in Directory.EnumerateDirectories(FerryNode.DragRoot))
                if (DateTime.UtcNow - Directory.GetCreationTimeUtc(dir) > TimeSpan.FromDays(1)) Directory.Delete(dir, true);
        }
        catch (Exception) { }
    }

    /// <summary>Plik z telefonu (strona Ferry w przeglądarce) — do historii i dymek.</summary>
    public void PhoneReceived(string path, long size)
    {
        TransferLog.Add(new HistoryEntry(Guid.NewGuid(), DateTime.UtcNow, null, "Telefon", true, 1, size, [path], true, null, 0));
        Notify?.Invoke("Odebrano z telefonu", Path.GetFileName(path), path);
        if (Settings.OpenFolderAfterReceive) KnownFolders.Reveal(path);
    }

    /// <summary>„Wyślij ponownie” z historii — tylko wysłane, gdy pliki jeszcze istnieją, a urządzenie jest sparowane.</summary>
    public string? Resend(HistoryEntry entry)
    {
        var paths = entry.Paths.Where(p => File.Exists(p) || Directory.Exists(p)).ToList();
        if (paths.Count == 0) return "Tych plików już nie ma.";
        var device = Devices.FirstOrDefault(d => d.Id == entry.PeerId && d.Paired);
        if (device == null) return "To urządzenie nie jest już sparowane.";
        SendFiles(paths, device);
        return null;
    }

    public bool CanResend(HistoryEntry entry) => !entry.Incoming && entry.PeerId != null && Store.Get(entry.PeerId) != null;

    public void Reveal(HistoryEntry entry)
    {
        var existing = entry.Paths.FirstOrDefault(p => File.Exists(p) || Directory.Exists(p));
        if (existing != null) KnownFolders.Reveal(existing);
        else if (entry.Incoming) OpenDownloads();
    }

    public void Dispose()
    {
        _syncTimer.Stop();
        SharedMouse.Dispose();
        _tick.Stop();
        _discovery?.Dispose();
        Node.Dispose();
        Clipboard.Dispose();
    }
}

/// <summary>Prośba o parowanie dla okna z kodem.</summary>
public sealed record PairingRequest(string PeerId, string Name, string Platform, string Code, bool Incoming, CancellationToken Cancelled);

/// <summary>Wpis historii schowka.</summary>
public sealed class ClipItemVM(ClipboardContent content, string? from, DateTime date)
{
    public ClipboardContent Content { get; } = content;
    public string? From { get; } = from;
    public DateTime Date { get; } = date;
    public bool IsImage => Content.IsImage;
    public string Preview => Content.Text is { } t ? t.Trim().Replace("\r", " ").Replace("\n", " ") : "Obrazek";
    public string Source => $"{From ?? "Ten komputer"} · {Date:HH:mm}";
    public System.Windows.Media.Imaging.BitmapSource? Thumbnail =>
        Content.Png is { } png ? ClipboardWatcher.DecodePng(png) : null;
}

