using System.Collections.ObjectModel;
using System.IO;
using Ferry.Core;

namespace Ferry;

/// <summary>Członek grupy do pokazania.</summary>
public sealed record GroupMemberVM(string Id, string Name, string Platform, bool IsMe, bool Online, bool Pending)
{
    public string Glyph => Platform == "windows" ? "" : "";
    public string Status => IsMe ? "Ten komputer" : Pending ? "Łączenie…" : Online ? "W sieci" : "Poza siecią";
    /// <summary>Podgląd / sterowanie przy członku (nie przy sobie i nie w trakcie łączenia).</summary>
    public bool CanView => !IsMe && Online && !Pending;
}

/// <summary>Grupa ogłaszana przez komputery w sieci, do której ten komputer nie należy.</summary>
public sealed record NearbyGroupVM(string Id, string Name, IReadOnlyList<string> Hosts)
{
    public string HostsText => Hosts.Count == 1 ? "1 komputer w sieci" : $"Komputery w sieci: {Hosts.Count}";
}

/// <summary>Grupy połączeń (PROTOCOL 9) — jak FerryModel+Groups/GroupSync/GroupScreen na Macu.</summary>
public sealed partial class AppModel
{
    public GroupStore GroupStore { get; } = new(Settings.Folder);
    public ObservableCollection<FerryGroup> Groups { get; } = [];
    /// <summary>Ile razy z rzędu próbujemy sparować się automatycznie z członkiem grupy, zanim przestaniemy (do restartu).</summary>
    public const int GroupAttemptLimit = 3;
    public static readonly TimeSpan GroupRetry = TimeSpan.FromMinutes(1);
    private readonly Dictionary<string, (DateTime At, int Failures)> _groupAttempts = new();
    private readonly HashSet<string> _groupJoining = [];
    /// <summary>Grupy, którym nadajemy ekran, i komu już o tym powiedzieliśmy („grupa:komputer”).</summary>
    private readonly HashSet<string> _streamingGroups = [], _streamAnnounced = [];
    /// <summary>Kto nadaje ekran w danej grupie (id komputerów).</summary>
    private readonly Dictionary<string, HashSet<string>> _liveStreams = new();

    public event Action? GroupsChanged;

    private void SetupGroups()
    {
        Node.Groups = GroupStore;
        GroupStore.Changed += () => _ui.BeginInvoke(RefreshGroups);
        RefreshGroups();
    }

    public void RefreshGroups()
    {
        var all = GroupStore.All;
        Groups.Clear();
        foreach (var group in all) Groups.Add(group);
        Raise(nameof(HasGroups));
        GroupsChanged?.Invoke();
    }

    public bool HasGroups => Groups.Count > 0;
    public FerryGroup? Group(string id) => Groups.FirstOrDefault(g => g.Id == id);

    /// <summary>Ten komputer, sparowani członkowie (z grupą) i komputery w sieci ogłaszające grupę, z którymi łączenie jeszcze trwa.</summary>
    public List<GroupMemberVM> Members(FerryGroup group)
    {
        var result = new List<GroupMemberVM> { new(Node.Identity.Id, DeviceName, "windows", true, true, false) };
        foreach (var peer in Store.All.Where(p => p.GroupIds.Contains(group.Id)))
        {
            var device = Devices.FirstOrDefault(d => d.Id == peer.Id);
            result.Add(new GroupMemberVM(peer.Id, device?.Name ?? peer.Name, peer.Platform, false, device?.Online ?? false, false));
        }
        var now = DateTime.UtcNow;
        foreach (var beacon in _beacons.Values.Where(b => now - b.Seen < OnlineWindow && b.Groups.Any(g => g.Id == group.Id) && result.All(r => r.Id != b.Id)))
            result.Add(new GroupMemberVM(beacon.Id, beacon.Name, beacon.Platform, false, true, true));
        return result;
    }

    /// <summary>Grupy ogłaszane w sieci, do których ten komputer nie należy.</summary>
    public List<NearbyGroupVM> NearbyGroups()
    {
        var now = DateTime.UtcNow;
        var found = new Dictionary<string, (string Name, List<string> Hosts)>();
        foreach (var beacon in _beacons.Values.Where(b => now - b.Seen < OnlineWindow).OrderBy(b => b.Id, StringComparer.Ordinal))
            foreach (var advertised in beacon.Groups.Where(g => Group(g.Id) == null))
            {
                if (!found.TryGetValue(advertised.Id, out var entry)) found[advertised.Id] = entry = (advertised.Name, []);
                entry.Hosts.Add(beacon.Id);
            }
        return found.Select(f => new NearbyGroupVM(f.Key, f.Value.Name, f.Value.Hosts)).OrderBy(g => g.Name, StringComparer.CurrentCultureIgnoreCase).ToList();
    }

    /// <summary>Nowa grupa z tym komputerem jako pierwszym członkiem. Zwraca opis błędu albo null.</summary>
    public string? CreateGroup(string name, string pinText)
    {
        var clean = FerryGroup.CleanName(name);
        if (clean.Length == 0) return "Podaj nazwę grupy.";
        if (GroupCrypto.NormalizePin(pinText) is not { } pin) return "PIN to od 4 do 8 cyfr.";
        GroupStore.Save(new FerryGroup(Guid.NewGuid().ToString().ToLowerInvariant(), clean, pin));
        RefreshGroups();
        AnnounceNow();
        return null;
    }

    public bool IsJoining(string groupId) => _groupJoining.Contains(groupId);

    /// <summary>Dołącza do grupy z sieci PIN-em: próbuje kolejnych członków (zły PIN kończy od razu). Zwraca opis błędu albo null.</summary>
    public async Task<string?> JoinGroupAsync(NearbyGroupVM nearby, string pinText)
    {
        if (GroupCrypto.NormalizePin(pinText) is not { } pin) return "PIN to od 4 do 8 cyfr.";
        _groupJoining.Add(nearby.Id);
        try
        {
            Exception last = new FerryException(FerryError.Unreachable);
            foreach (var hostId in nearby.Hosts)
            {
                if (!_beacons.TryGetValue(hostId, out var beacon)) continue;
                try
                {
                    var join = await Task.Run(() => Node.JoinGroupAsync(nearby.Id, pin, beacon.Host, beacon.Port));
                    GroupStore.Save(new FerryGroup(nearby.Id, join.GroupName.Length == 0 ? nearby.Name : join.GroupName, pin));
                    RefreshGroups();
                    Refresh();
                    AnnounceNow();
                    // Pozostali członkowie: sparowanie od razu (nie czekamy na następne rozgłoszenie).
                    ReconcileGroups();
                    return null;
                }
                catch (FerryException e) when (e.Code == "pin") { return "Zły PIN."; }
                catch (Exception e) { last = e; }
            }
            return last.Message;
        }
        finally
        {
            _groupJoining.Remove(nearby.Id);
        }
    }

    /// <summary>Wychodzi z grupy: członkowie dostają group-leave, a komputery sparowane tylko przez tę grupę są zapominane.</summary>
    public void LeaveGroup(FerryGroup group)
    {
        var peers = Store.All.Where(p => p.GroupIds.Contains(group.Id)).ToList();
        foreach (var peer in peers)
        {
            if (Devices.FirstOrDefault(d => d.Id == peer.Id) is not { Online: true, Host: { } host } device) continue;
            var port = device.Port ?? FerryNode.DefaultPort;
            _ = Task.Run(async () => { try { await Node.NotifyGroupLeaveAsync(group.Id, peer, host, port); } catch (Exception) { } });
        }
        SetGroupSync(group, false);
        SetStreaming(group, false);
        SetGroupControl(group, false);
        _liveStreams.Remove(group.Id);
        GroupStore.Remove(group.Id);
        // Chwilę później (wiadomości wyszły), żeby group-leave szło jeszcze ze starym kluczem.
        _ = Task.Delay(2000).ContinueWith(_ => _ui.BeginInvoke(() => { foreach (var peer in peers) DropGroup(group.Id, peer.Id); }));
        RefreshGroups();
        AnnounceNow();
    }

    /// <summary>Usuwa grupę u komputera; sparowany tylko przez grupy i bez żadnej wspólnej grupy — zapominany.</summary>
    private void DropGroup(string groupId, string peerId)
    {
        Store.SetGroup(groupId, false, peerId);
        if (Store.Get(peerId) is { ViaGroup: true } peer && peer.GroupIds.Count == 0 && Devices.FirstOrDefault(d => d.Id == peerId) is { } device)
            Forget(device);
        Refresh();
        GroupsChanged?.Invoke();
    }

    public void UnlockGroup(FerryGroup group)
    {
        GroupStore.Unlock(group.Id);
        _groupAttempts.Clear();
        RefreshGroups();
    }

    /// <summary>Wysyła pliki do wszystkich członków grupy w sieci.</summary>
    public void SendFilesToGroup(IEnumerable<string> paths, FerryGroup group)
    {
        var list = paths.ToList();
        foreach (var member in Members(group).Where(m => !m.IsMe && !m.Pending))
            if (Devices.FirstOrDefault(d => d.Id == member.Id && d.Paired) is { } device) SendFiles(list, device, group.Id);
    }

    /// <summary>Czy ten komputer ma zacząć dołączanie do członka grupy: tylko mniejsze id (bez dwóch rozmów naraz), raz na minutę,
    /// po <see cref="GroupAttemptLimit"/> nieudanych — wcale (np. ktoś podszywa się pod grupę).</summary>
    public static bool ShouldAutoJoin(string me, string them, (DateTime At, int Failures)? attempt, DateTime now) =>
        string.CompareOrdinal(me, them) < 0 && (attempt is not { } a || a.Failures < GroupAttemptLimit && now - a.At >= GroupRetry);

    /// <summary>Członkowie moich grup widziani w sieci, z którymi nie ma jeszcze potwierdzonej grupy: automatyczne dołączenie PIN-em.
    /// Także sparowani kodem — znacznik grupy daje dostęp (folder, ekran), a samo rozgłoszenie da się podrobić.</summary>
    private void ReconcileGroups()
    {
        var now = DateTime.UtcNow;
        var mine = Groups.Where(g => !g.Locked).ToDictionary(g => g.Id);
        if (mine.Count == 0) return;
        foreach (var beacon in _beacons.Values.Where(b => now - b.Seen < OnlineWindow).ToList())
        {
            var known = Store.Get(beacon.Id)?.GroupIds ?? [];
            if (beacon.Groups.Select(g => mine.GetValueOrDefault(g.Id)).FirstOrDefault(g => g != null && !known.Contains(g.Id)) is not { } first) continue;
            (DateTime, int)? attempt = _groupAttempts.TryGetValue(beacon.Id, out var a) ? a : null;
            if (!ShouldAutoJoin(Node.Identity.Id, beacon.Id, attempt, now)) continue;
            var failures = attempt?.Item2 ?? 0;
            _groupAttempts[beacon.Id] = (now, failures);
            var id = beacon.Id;
            _ = Task.Run(async () =>
            {
                bool ok;
                try { await Node.JoinGroupAsync(first.Id, first.Pin, beacon.Host, beacon.Port); ok = true; }
                catch (Exception) { ok = false; }
                await _ui.InvokeAsync(() =>
                {
                    if (ok) _groupAttempts.Remove(id); else _groupAttempts[id] = (DateTime.UtcNow, failures + 1);
                    Refresh();
                    RefreshGroups();
                });
            });
        }
    }

    private void GroupsTick()
    {
        ReconcileGroups();
        AnnounceStreams();
    }

    // ------------------------------------------------------------------ IFerryHost (wątki sieci)

    public void JoinedGroup(string group, PairedPeer peer, bool incoming) => _ui.BeginInvoke(() =>
    {
        Refresh();
        RefreshGroups();
        if (incoming && Group(group) is { } g) Notify?.Invoke($"Grupa „{g.Name}”", $"Dołączył: {peer.Name}", null);
    });

    public void GroupPinFailed(string group, bool locked) => _ui.BeginInvoke(() =>
    {
        RefreshGroups();
        if (Group(group) is not { } g) return;
        if (locked) Notify?.Invoke($"Grupa „{g.Name}” zablokowana", "Za dużo błędnych PIN-ów. Nikt nie dołączy, dopóki nie klikniesz „Odblokuj” (Ferry → Grupy).", null);
        else Notify?.Invoke($"Grupa „{g.Name}”", "Ktoś podał zły PIN.", null);
    });

    public void PeerLeftGroup(string peerId, string group) => _ui.BeginInvoke(() => DropGroup(group, peerId));

    // ------------------------------------------------------------------ wspólny folder grupy (PROTOCOL 9.7)

    public bool IsGroupSyncing(string groupId) => Settings.SyncGroupIds.Contains(groupId);
    public static string GroupSyncKey(string groupId, string peerId) => $"group-{groupId}-{peerId}";
    private readonly HashSet<string> _groupSyncRunning = [];
    private readonly Dictionary<string, DateTime> _groupSyncLast = new();
    private readonly Dictionary<string, string?> _groupSyncSignatures = new();

    public SyncFolder? GroupSyncFolder(string groupId) =>
        Group(groupId) is { } g ? new SyncFolder(Path.Combine(SyncRoot, SyncFolderName("group:" + g.Id, g.Name))) : null;

    public void SetGroupSync(FerryGroup group, bool on)
    {
        if (on)
        {
            if (Settings.SyncGroupIds.Contains(group.Id)) return;
            Settings.SyncGroupIds.Add(group.Id);
            if (GroupSyncFolder(group.Id) is { } folder) Directory.CreateDirectory(folder.Root);
            SyncState("group:" + group.Id).Text = "Czekam na członków grupy…";
        }
        else
        {
            if (!Settings.SyncGroupIds.Remove(group.Id)) return;
            _groupSyncSignatures.Remove(group.Id);
            // Bazy par: po ponownym włączeniu pierwsza runda od zera (nic nie jest usuwane).
            foreach (var peer in Store.All.Where(p => p.GroupIds.Contains(group.Id)))
                try { File.Delete(BasePath(GroupSyncKey(group.Id, peer.Id))); } catch (Exception) { }
        }
        Settings.Save();
        GroupsChanged?.Invoke();
    }

    public void OpenGroupSyncFolder(FerryGroup group)
    {
        if (GroupSyncFolder(group.Id) is not { } folder) return;
        Directory.CreateDirectory(folder.Root);
        KnownFolders.Open(folder.Root);
    }

    private List<DeviceVM> GroupSyncPeers(string groupId) =>
        Devices.Where(d => d.Paired && d.Online && (Store.Get(d.Id)?.GroupIds.Contains(groupId) ?? false)).ToList();

    /// <summary>Co 5 s: zmiana w folderze grupy → prowadzący rundy z członkami, nieprowadzący daje znać; prowadzący i tak co 30 s.</summary>
    private readonly HashSet<string> _groupSyncSigning = [];

    private void GroupSyncTick()
    {
        foreach (var groupId in Settings.SyncGroupIds.ToList())
        {
            if (_groupSyncSigning.Contains(groupId) || GroupSyncFolder(groupId) is not { } folder) continue;
            if (!ShouldScanSync($"group:{groupId}")) continue;
            _groupSyncSigning.Add(groupId);
            _ = Task.Run(folder.Signature).ContinueWith(t => _ui.BeginInvoke(() =>
            {
                _groupSyncSigning.Remove(groupId);
                if (t.IsCompletedSuccessfully && Settings.SyncGroupIds.Contains(groupId)) ApplyGroupSyncSignature(groupId, t.Result);
            }));
        }
    }

    private void ApplyGroupSyncSignature(string groupId, string signature)
    {
        {
            _groupSyncSignatures.TryGetValue(groupId, out var previous);
            var changed = previous != null && signature != previous;
            _groupSyncSignatures[groupId] = signature;
            foreach (var device in GroupSyncPeers(groupId))
            {
                var key = GroupSyncKey(groupId, device.Id);
                if (IsSyncLeader(device.Id))
                {
                    if (previous == null || changed || _syncRequests.Contains(key) || DateTime.UtcNow - _groupSyncLast.GetValueOrDefault(key) > TimeSpan.FromSeconds(30))
                        GroupSyncRound(groupId, device);
                }
                else if (changed && Address(device) is { } a)
                {
                    _ = Task.Run(async () => { try { await Node.PokeSyncAsync(a.Item1, a.Item2, a.Item3, groupId); } catch (Exception) { } });
                }
            }
        }
    }

    /// <summary>Runda folderu grupy z jednym członkiem (tylko prowadzący pary).</summary>
    private void GroupSyncRound(string groupId, DeviceVM device)
    {
        var key = GroupSyncKey(groupId, device.Id);
        if (_groupSyncRunning.Contains(key) || GroupSyncFolder(groupId) is not { } folder || Address(device) is not { } address) return;
        var (peer, host, port) = address;
        _groupSyncRunning.Add(key);
        _syncRequests.Remove(key);
        _groupSyncLast[key] = DateTime.UtcNow;
        var state = SyncState("group:" + groupId);
        state.Syncing = true;
        var @base = LoadBase(key);
        var askAlways = Settings.ConfirmSyncChanges;
        var decision = _syncDecisions.TryGetValue(key, out var d) && d.Until > DateTime.UtcNow ? d.Accept : (bool?)null;
        _ = Task.Run(async () =>
        {
            string text;
            List<SyncAction>? needs = null;
            try
            {
                var (newBase, report) = await Node.SyncRoundAsync(peer, host, port, folder, @base,
                    actions => !askAlways && !SyncPlanner.IsMassDeletion(actions) ? true : decision, groupId);
                SaveBase(key, newBase);
                text = Describe(report);
            }
            catch (SyncNeedsApprovalException e) { needs = e.Actions; text = "Czekam na Twoją decyzję…"; }
            catch (FerryException e) when (e.Code == "disabled") { text = $"{device.Name}: włącz tam wspólny folder tej grupy."; }
            catch (FerryException e) when (e.Code == "unsupported") { text = $"{device.Name} ma starszą wersję Ferry — zaktualizuj go."; }
            catch (Exception e) { text = $"{device.Name}: {Describe(e, device.Id)}"; }
            await _ui.InvokeAsync(() =>
            {
                _groupSyncRunning.Remove(key);
                state.Syncing = _groupSyncRunning.Any(k => k.StartsWith($"group-{groupId}-"));
                state.Text = text;
                if (needs != null)
                    AskSyncApproval(key, "group:" + groupId, device.Name, needs,
                        $"{device.Name} chce zmienić pliki w folderze grupy „{Group(groupId)?.Name}”", () => GroupSyncRound(groupId, device));
            });
        });
    }

    /// <summary>Strona odpowiadająca: folder grupy, gdy tu włączony, a komputer jest w tej grupie (potwierdzony PIN-em).</summary>
    public SyncFolder? GroupSyncFolderFor(string group, PairedPeer peer) =>
        Settings.SyncGroupIds.Contains(group) && Store.Get(peer.Id)?.GroupIds.Contains(group) == true ? GroupSyncFolder(group) : null;

    public void GroupSyncPoked(PairedPeer peer, string group) => _ui.BeginInvoke(() =>
    {
        if (!Settings.SyncGroupIds.Contains(group) || Devices.FirstOrDefault(d => d.Id == peer.Id) is not { } device) return;
        _syncRequests.Add(GroupSyncKey(group, peer.Id));
        if (IsSyncLeader(peer.Id)) GroupSyncRound(group, device);
    });

    // ------------------------------------------------------------------ ekran w grupie (PROTOCOL 9.8)

    public bool IsStreaming(string groupId) => _streamingGroups.Contains(groupId);
    public bool AllowsGroupControl(string groupId) => Settings.GroupControlIds.Contains(groupId);

    /// <summary>Co wolno komputerowi z tych grup: nadawanie = oglądanie, „pozwól sterować” = oglądanie i sterowanie.</summary>
    public static (bool View, bool Control) GroupAccess(IEnumerable<string> peerGroups, IReadOnlySet<string> streaming, IEnumerable<string> control)
    {
        var groups = peerGroups.ToList();
        var canControl = groups.Any(control.Contains);
        return (canControl || groups.Any(streaming.Contains), canControl);
    }

    /// <summary>Kto teraz nadaje ekran tej grupie (tylko komputery w sieci).</summary>
    public List<DeviceVM> Streamers(string groupId) =>
        _liveStreams.TryGetValue(groupId, out var ids) ? Devices.Where(d => ids.Contains(d.Id) && d.Online && d.Paired).ToList() : [];

    public void SetStreaming(FerryGroup group, bool on)
    {
        // Zbiory czytane też z wątków sieci (RemoteAccessFor) — zmiany pod zamkiem.
        if (on)
        {
            lock (_streamingGroups) _streamingGroups.Add(group.Id);
            AnnounceStreams();
        }
        else
        {
            lock (_streamingGroups) _streamingGroups.Remove(group.Id);
            foreach (var key in _streamAnnounced.Where(k => k.StartsWith(group.Id + ":")).ToList())
            {
                _streamAnnounced.Remove(key);
                TellStream(group.Id, false, key[(group.Id.Length + 1)..]);
            }
        }
        GroupsChanged?.Invoke();
    }

    public void SetGroupControl(FerryGroup group, bool on)
    {
        lock (_streamingGroups)
        {
            if (on) { if (!Settings.GroupControlIds.Contains(group.Id)) Settings.GroupControlIds.Add(group.Id); }
            else Settings.GroupControlIds.Remove(group.Id);
        }
        Settings.Save();
        GroupsChanged?.Invoke();
    }

    /// <summary>Członkowie w sieci, którym jeszcze nie powiedzieliśmy, że nadajemy (także ci, którzy pojawili się później).</summary>
    private void AnnounceStreams()
    {
        foreach (var groupId in _streamingGroups.ToList())
        {
            if (Group(groupId) is not { } group) { lock (_streamingGroups) _streamingGroups.Remove(groupId); continue; }
            foreach (var member in Members(group).Where(m => !m.IsMe && m.Online && !m.Pending))
                if (_streamAnnounced.Add(groupId + ":" + member.Id)) TellStream(groupId, true, member.Id);
        }
        // Kto zniknął z sieci — przy powrocie dostanie wiadomość jeszcze raz.
        var online = Devices.Where(d => d.Online).Select(d => d.Id).ToHashSet();
        _streamAnnounced.RemoveWhere(k => k.IndexOf(':') is var i && (i < 0 || !online.Contains(k[(i + 1)..])));
    }

    private void TellStream(string groupId, bool on, string peerId)
    {
        if (Devices.FirstOrDefault(d => d.Id == peerId) is not { } device || Address(device) is not { } a) return;
        _ = Task.Run(async () =>
        {
            try { await Node.NotifyGroupStreamAsync(groupId, on, a.Item1, a.Item2, a.Item3); }
            catch (Exception) { if (on) await _ui.InvokeAsync(() => _streamAnnounced.Remove(groupId + ":" + peerId)); } // następny cykl spróbuje
        });
    }

    public void GroupStream(string peerId, string group, bool on) => _ui.BeginInvoke(() =>
    {
        // Tylko potwierdzony członek tej grupy (PIN), nie każdy sparowany komputer.
        if (Group(group) is not { } g || Store.Get(peerId)?.GroupIds.Contains(group) != true) return;
        if (on)
        {
            if (!_liveStreams.TryGetValue(group, out var set)) _liveStreams[group] = set = [];
            if (set.Add(peerId) && Devices.FirstOrDefault(d => d.Id == peerId) is { } device)
                Notify?.Invoke($"{device.Name} nadaje ekran", $"Grupa „{g.Name}” — kliknij „Oglądaj” w Ferry (Grupy albo Sieć).", null);
        }
        else if (_liveStreams.TryGetValue(group, out var set)) set.Remove(peerId);
        GroupsChanged?.Invoke();
    });

    /// <summary>Grupy do rozgłoszenia (bez PIN-u).</summary>
    private IReadOnlyList<AdvertisedGroup> AdvertisedGroups() => GroupStore.All.Select(g => new AdvertisedGroup(g.Id, g.Name)).ToList();
}
