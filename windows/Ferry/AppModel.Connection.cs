using System.Windows;
using Ferry.Core;

namespace Ferry;

/// <summary>Rozłączanie bez zapominania, „Połącz” po obu stronach, łączenie automatyczne (PROTOCOL 8.5, 8.6) — jak na Macu.</summary>
public sealed partial class AppModel
{
    private readonly object _connLock = new();
    /// <summary>Rozłączone komputery: zostają sparowane, ale nic z nimi nie wymieniamy (ich połączenia dostają „paused”).</summary>
    private readonly HashSet<string> _disconnected = [];
    /// <summary>Komputery, które rozłączyły ten (powiadomienie „pause” albo odmowa „paused”); sprawdzane co 20 s.</summary>
    private readonly HashSet<string> _remotePaused = [];
    /// <summary>Komputery, które zamknęły Ferry (napis „Ferry wyłączony na drugim komputerze”).</summary>
    private readonly HashSet<string> _peerQuit = [];
    /// <summary>Po starcie: komputery, którym już wysłaliśmy „resume / auto” (każdemu raz, gdy pojawi się w sieci).</summary>
    private readonly HashSet<string> _autoResumed = [];
    /// <summary>Otwarte podglądy ekranu (id komputera) — rozłączenie je zamyka.</summary>
    private readonly List<(string PeerId, Window Window)> _viewers = [];

    /// <summary>Przy starcie: komputery bez „Łącz automatycznie” są rozłączone, dopóki nie klikniesz „Połącz”.</summary>
    private void LoadDisconnected()
    {
        lock (_connLock) foreach (var id in Settings.AutoConnectOff) _disconnected.Add(id);
    }

    public bool IsDisconnected(string peerId) { lock (_connLock) return _disconnected.Contains(peerId); }

    /// <summary>Stan rozłączenia komputera do listy (pod zamkiem — zbiory zmieniają też wątki sieci).</summary>
    private (bool Disconnected, bool PausedByPeer, bool Quit, bool AutoConnect) ConnectionState(string peerId)
    {
        lock (_connLock)
            return (_disconnected.Contains(peerId), _remotePaused.Contains(peerId), _peerQuit.Contains(peerId), !Settings.AutoConnectOff.Contains(peerId));
    }

    public void Disconnect(DeviceVM device)
    {
        // Moja decyzja (nie skutek rozłączenia przez drugą stronę) — trzyma się, dopóki nie kliknę „Połącz”.
        lock (_connLock) _remotePaused.Remove(device.Id);
        TellPeer(device, paused: true);
        ApplyDisconnect(device.Id);
    }

    /// <summary>„Połącz” po którejkolwiek stronie łączy obie (druga dostaje „resume”).</summary>
    public void Connect(DeviceVM device)
    {
        lock (_connLock)
        {
            _disconnected.Remove(device.Id);
            _remotePaused.Remove(device.Id);
            _peerQuit.Remove(device.Id);
        }
        TellPeer(device, paused: false);
        Refresh();
    }

    public void SetAutoConnect(DeviceVM device, bool on)
    {
        // Lista czytana też z wątków sieci (AllowsSessionFrom) — zmiana pod zamkiem.
        lock (_connLock)
        {
            if (on) Settings.AutoConnectOff.Remove(device.Id);
            else if (!Settings.AutoConnectOff.Contains(device.Id)) Settings.AutoConnectOff.Add(device.Id);
        }
        Settings.Save();
        Refresh();
    }

    /// <summary>Rozłączenie tutaj: nic nie wymieniamy, trwające rozmowy (podgląd, sterowanie, wspólna mysz) są przerywane.</summary>
    private void ApplyDisconnect(string peerId)
    {
        lock (_connLock) _disconnected.Add(peerId);
        Node.DropSessions(peerId);
        foreach (var viewer in _viewers.Where(v => v.PeerId == peerId).ToList()) viewer.Window.Close();
        if (Settings.KvmPeerIds.Contains(peerId) && SharedMouse.IsActive)
        {
            SharedMouse.Stop();
            UpdateSharedMouse();
        }
        if (Devices.FirstOrDefault(d => d.Id == peerId) is { } device)
        {
            device.Error = "";
            device.StatusLine = "";
        }
        Refresh();
    }

    /// <summary>Druga strona od razu wie, że jest rozłączona (i nie próbuje synchronizować ani wysyłać).</summary>
    private void TellPeer(DeviceVM device, bool paused, string? reason = null)
    {
        if (Store.Get(device.Id) is not { } peer || device.Host == null) return;
        var (host, port) = (device.Host, device.Port ?? FerryNode.DefaultPort);
        _ = Task.Run(async () => { try { await Node.NotifyPauseAsync(paused, peer, host, port, reason); } catch (Exception) { } });
    }

    /// <summary>Druga strona nas rozłączyła (powiadomienie albo odmowa „paused”) — rozłączamy się też tutaj; obie strony mają „Połącz”.</summary>
    public void NotePausedByPeer(string peerId)
    {
        bool already;
        lock (_connLock)
        {
            _remotePaused.Add(peerId);
            already = _disconnected.Contains(peerId);
        }
        if (!already) ApplyDisconnect(peerId); else Refresh();
    }

    /// <summary>Odpowiedział normalnie — już nas nie rozłącza; jeśli byliśmy rozłączeni tylko przez niego, łączymy się.</summary>
    private void NoteAnswered(string peerId)
    {
        lock (_connLock)
        {
            if (!_remotePaused.Remove(peerId)) return;
            _peerQuit.Remove(peerId);
            if (!Settings.AutoConnectOff.Contains(peerId)) _disconnected.Remove(peerId);
        }
        Refresh();
    }

    /// <summary>Co zrobić z połączeniem od tego komputera (PROTOCOL 8.5).</summary>
    public enum SessionDecision { Allow, Refuse, Reconnect }

    /// <summary>Rozłączony tylko dlatego, że druga strona nas rozłączyła, a ona znowu normalnie się odzywa → połączyła się
    /// z powrotem („resume” nie dotarło albo stara wersja go nie wysyła) — łączymy się też. Moje rozłączenie (albo wyłączone
    /// „Łącz automatycznie”) trzyma się do „Połącz”.</summary>
    public static SessionDecision Decide(bool disconnected, bool pausedByPeer, bool autoConnectOff) =>
        !disconnected ? SessionDecision.Allow : pausedByPeer && !autoConnectOff ? SessionDecision.Reconnect : SessionDecision.Refuse;

    /// <summary>„Połącz” (bez powodu) łączy zawsze; łączenie automatyczne po starcie drugiej strony — tylko gdy tu też włączone.</summary>
    public static bool ResumeConnects(string? reason, bool autoConnectOff) => reason != "auto" || !autoConnectOff;

    public bool AllowsSessionFrom(string peerId)
    {
        SessionDecision decision;
        lock (_connLock)
        {
            decision = Decide(_disconnected.Contains(peerId), _remotePaused.Contains(peerId), Settings.AutoConnectOff.Contains(peerId));
            if (decision == SessionDecision.Reconnect)
            {
                _remotePaused.Remove(peerId);
                _peerQuit.Remove(peerId);
                _disconnected.Remove(peerId);
            }
        }
        if (decision == SessionDecision.Reconnect) _ui.BeginInvoke(Refresh);
        return decision != SessionDecision.Refuse;
    }

    public void PeerPaused(string peerId, bool paused, string? reason) => _ui.BeginInvoke(() =>
    {
        if (paused)
        {
            lock (_connLock) { if (reason == "quit") _peerQuit.Add(peerId); else _peerQuit.Remove(peerId); }
            NotePausedByPeer(peerId);
            return;
        }
        lock (_connLock)
        {
            _remotePaused.Remove(peerId);
            _peerQuit.Remove(peerId);
            if (ResumeConnects(reason, Settings.AutoConnectOff.Contains(peerId))) _disconnected.Remove(peerId);
        }
        Refresh();
    });

    /// <summary>Łączenie automatyczne po uruchomieniu: każdy sparowany komputer z „Łącz automatycznie” dostaje raz
    /// „resume / auto”, gdy pojawi się w sieci — łączy się też, jeśli u siebie ma łączenie automatyczne.</summary>
    private void AutoResumeTick()
    {
        foreach (var device in Devices.Where(d => d.Paired && d.Nearby && d.AutoConnect && !_autoResumed.Contains(d.Id)))
        {
            bool mine;
            lock (_connLock) mine = _disconnected.Contains(device.Id) && !_remotePaused.Contains(device.Id);
            if (mine) continue; // moje rozłączenie w tej sesji trzyma się
            _autoResumed.Add(device.Id);
            TellPeer(device, paused: false, reason: "auto");
        }
    }

    /// <summary>Zamykanie Ferry: połączone komputery dostają „pause / quit” i rozłączają się od razu (najwyżej 1,5 s czekania).</summary>
    public async Task AnnounceQuitAsync()
    {
        var targets = OnlinePaired.Select(d => (Peer: Store.Get(d.Id), d.Host, Port: d.Port ?? FerryNode.DefaultPort))
            .Where(t => t.Peer != null && t.Host != null).ToList();
        if (targets.Count == 0) return;
        var sends = Task.WhenAll(targets.Select(t => Task.Run(async () =>
        {
            try { await Node.NotifyPauseAsync(true, t.Peer!, t.Host!, t.Port, "quit"); } catch (Exception) { }
        })));
        await Task.WhenAny(sends, Task.Delay(1500));
    }

    /// <summary>Błąd „paused” przy czymkolwiek = druga strona nas rozłączyła.</summary>
    private static bool IsPaused(Exception e) => e is FerryException { Code: "paused" };

    private void TrackViewer(string peerId, Window window)
    {
        _viewers.Add((peerId, window));
        window.Closed += (_, _) => _viewers.RemoveAll(v => v.Window == window);
    }
}
