using System.Collections.ObjectModel;
using Ferry.Core;

namespace Ferry;

/// <summary>Prośba czekająca na „Akceptuj” / „Odrzuć” (przychodzące pliki, zmiany w Ferry Sync).</summary>
public sealed class ApprovalVM(string title, string detail, DateTime deadline) : Observable
{
    public Guid Id { get; } = Guid.NewGuid();
    public string Title { get; } = title;
    public string Detail { get; } = detail;
    public DateTime Deadline { get; } = deadline;
    public string Remaining => $"{Math.Max(0, (int)Math.Ceiling((Deadline - DateTime.UtcNow).TotalSeconds))} s";
    public void Tick() => Raise(nameof(Remaining));
    internal TaskCompletionSource<bool> Answer { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
}

/// <summary>Zgody (PROTOCOL 8.1, 8.2): pasek w oknie i nad zasobnikiem + dymek; brak odpowiedzi = odmowa.</summary>
public sealed partial class AppModel
{
    public ObservableCollection<ApprovalVM> Approvals { get; } = [];
    public bool HasApprovals => Approvals.Count > 0;
    /// <summary>Prośba się pojawiła — App pokazuje okno Ferry (bez tego mogłaby zostać niezauważona).</summary>
    public event Action<ApprovalVM>? ApprovalRequested;

    public bool ConfirmIncomingFiles
    {
        get => Settings.ConfirmIncomingFiles;
        set { Settings.ConfirmIncomingFiles = value; Settings.Save(); Raise(nameof(ConfirmIncomingFiles)); }
    }

    public bool ConfirmSyncChanges
    {
        get => Settings.ConfirmSyncChanges;
        set { Settings.ConfirmSyncChanges = value; Settings.Save(); Raise(nameof(ConfirmSyncChanges)); }
    }

    /// <summary>Pyta użytkownika. Brak odpowiedzi w <paramref name="timeout"/> = odmowa. Można wołać z dowolnego wątku.</summary>
    public async Task<bool> RequestApprovalAsync(string title, string detail, TimeSpan timeout)
    {
        var request = new ApprovalVM(title, detail, DateTime.UtcNow + timeout);
        await _ui.InvokeAsync(() =>
        {
            Approvals.Add(request);
            Raise(nameof(HasApprovals));
            TickApprovals();
            Notify?.Invoke(title, $"{detail} — otwórz Ferry, żeby przyjąć albo odrzucić.", null);
            ApprovalRequested?.Invoke(request);
        });
        _ = Task.Delay(timeout).ContinueWith(_ => _ui.BeginInvoke(() => AnswerApproval(request, false)));
        return await request.Answer.Task;
    }

    public void AnswerApproval(ApprovalVM request, bool accept)
    {
        if (Approvals.Remove(request)) Raise(nameof(HasApprovals));
        request.Answer.TrySetResult(accept);
    }

    private System.Windows.Threading.DispatcherTimer? _approvalTimer;

    /// <summary>Odliczanie na pasku co sekundę — tylko, gdy jest na co czekać.</summary>
    private void TickApprovals()
    {
        if (_approvalTimer == null)
        {
            _approvalTimer = new System.Windows.Threading.DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
            _approvalTimer.Tick += (_, _) =>
            {
                foreach (var approval in Approvals) approval.Tick();
                if (Approvals.Count == 0) _approvalTimer.Stop();
            };
        }
        _approvalTimer.Start();
    }

    public async Task<bool> ApproveFilesAsync(int count, long bytes, PairedPeer from, TimeSpan timeout)
    {
        if (!Settings.ConfirmIncomingFiles) return true;
        return await RequestApprovalAsync($"{from.Name} chce wysłać pliki", $"{TransferVM.PluralFiles(count)} · {TransferVM.FormatBytes(bytes)}", timeout);
    }

    public async Task<bool> ApproveSyncChangeAsync(string path, bool deletion, PairedPeer from, TimeSpan timeout)
    {
        if (!Settings.ConfirmSyncChanges) return true;
        var cached = await _ui.InvokeAsync(() => _syncDecisions.TryGetValue(from.Id, out var d) && d.Until > DateTime.UtcNow ? d.Accept : (bool?)null);
        if (cached is { } known) return known;
        var accept = await RequestApprovalAsync($"{from.Name} chce zmienić pliki w Ferry Sync",
            deletion ? $"Usunięcie: {path}" : $"Zmiana: {path}", timeout - TimeSpan.FromSeconds(5));
        // Jedna decyzja na całą rundę synchronizacji (kolejne pliki od razu).
        await _ui.InvokeAsync(() => _syncDecisions[from.Id] = (accept, DateTime.UtcNow.AddMinutes(2)));
        return accept;
    }
}
