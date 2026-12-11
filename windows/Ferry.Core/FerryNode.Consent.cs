using System.Text.Json.Nodes;

namespace Ferry.Core;

/// <summary>Zgody użytkownika, podtrzymanie czekania (wait) i rozłączanie (pause/resume) — PROTOCOL 8.</summary>
public sealed partial class FerryNode
{
    /// <summary>Ile czekamy na „Akceptuj” przy przychodzących plikach, gdy nadawca nie zna „wait” (czeka na odpowiedź 30 s).</summary>
    public static readonly TimeSpan ApprovalTimeout = TimeSpan.FromSeconds(25);
    /// <summary>Gdy nadawca zna „wait” (PROTOCOL 8.4): do 2 minut, podtrzymywane co <see cref="WaitInterval"/>.</summary>
    public static readonly TimeSpan LongApprovalTimeout = TimeSpan.FromMinutes(2);
    /// <summary>Strona nieprowadząca Sync bez „wait” — prowadzący czeka na „ok” 60 s.</summary>
    public static readonly TimeSpan SyncApprovalTimeout = TimeSpan.FromSeconds(55);
    public static TimeSpan WaitInterval { get; set; } = TimeSpan.FromSeconds(10);
    /// <summary>Ile nadawca czeka na odpowiedź na „files” (każde „wait” liczy od nowa).</summary>
    public static TimeSpan ReplyTimeout { get; set; } = TimeSpan.FromSeconds(30);

    /// <summary>Czeka na decyzję użytkownika. Druga strona zna „wait” → do 2 min z „wait” co chwilę; inaczej <paramref name="shortTimeout"/>.
    /// Ostatnie „wait” zawsze wychodzi przed właściwą odpowiedzią.</summary>
    internal async Task<bool> WaitForDecisionAsync(Session session, TimeSpan shortTimeout, Func<TimeSpan, Task<bool>> decide)
    {
        var canWait = session.Has(Caps.Wait);
        var timeout = canWait ? LongApprovalTimeout : shortTimeout;
        session.Channel.Frames.SetTimeout(timeout + TimeSpan.FromSeconds(5));
        using var stop = new CancellationTokenSource();
        var keepalive = canWait ? Task.Run(async () =>
        {
            while (!stop.IsCancellationRequested)
            {
                try { await Task.Delay(WaitInterval, stop.Token); } catch (OperationCanceledException) { return; }
                try { await session.Channel.SendAsync(new JsonObject { ["t"] = "wait" }); } catch (FerryException) { return; }
            }
        }) : Task.CompletedTask;
        bool decision;
        try
        {
            using var limit = new CancellationTokenSource(timeout);
            var decided = decide(timeout);
            var finished = await Task.WhenAny(decided, Task.Delay(Timeout.Infinite, limit.Token));
            decision = finished == decided && await decided;
        }
        catch (Exception)
        {
            decision = false;
        }
        stop.Cancel();
        await keepalive;
        return decision;
    }

    // ------------------------------------------------------------------ trwające rozmowy (rozłączenie przerywa je od razu)

    private readonly Dictionary<string, HashSet<FrameChannel>> _activeSessions = new();

    private void Track(FrameChannel channel, string peerId, bool active)
    {
        lock (_activeSessions)
        {
            if (active)
            {
                if (!_activeSessions.TryGetValue(peerId, out var set)) _activeSessions[peerId] = set = [];
                set.Add(channel);
            }
            else if (_activeSessions.TryGetValue(peerId, out var set))
            {
                set.Remove(channel);
                if (set.Count == 0) _activeSessions.Remove(peerId);
            }
        }
    }

    /// <summary>Zamyka trwające rozmowy od tego komputera (podgląd, sterowanie, wspólna mysz) — przy rozłączeniu i „Zapomnij”.</summary>
    public void DropSessions(string peerId)
    {
        List<FrameChannel> channels;
        lock (_activeSessions)
        {
            channels = _activeSessions.TryGetValue(peerId, out var set) ? set.ToList() : [];
            _activeSessions.Remove(peerId);
        }
        foreach (var channel in channels) channel.Dispose();
    }

    /// <summary>Rozłączony komputer (PROTOCOL 8.5): przechodzi tylko „pause”/„resume”, reszta dostaje „paused”.</summary>
    private async Task RefusePausedAsync(Session session)
    {
        session.Channel.Frames.SetTimeout(TimeSpan.FromSeconds(10));
        Incoming? first = null;
        try { first = await session.Channel.ReceiveAsync(); } catch (FerryException) { }
        if (first?.Type is "pause" or "resume")
        {
            host.PeerPaused(session.Peer.Id, first.Type == "pause", Str(first.Message!, "reason"));
            try { await session.Channel.SendAsync(Ok()); } catch (FerryException) { }
        }
        else if (first != null)
        {
            try { await session.Channel.SendAsync(Error("paused")); } catch (FerryException) { }
        }
    }

    /// <summary>Daje znać drugiej stronie, że ją rozłączyliśmy (pause) albo połączyliśmy z powrotem (resume) — PROTOCOL 8.5, 8.6.</summary>
    public async Task NotifyPauseAsync(bool paused, PairedPeer peer, string remoteHost, int port, string? reason = null)
    {
        var session = await OpenSessionAsync(peer, remoteHost, port);
        using var channel = session.Channel;
        if (!session.Has(Caps.Pause)) return;
        channel.Frames.SetTimeout(TimeSpan.FromSeconds(10));
        var message = new JsonObject { ["t"] = paused ? "pause" : "resume" };
        if (reason != null) message["reason"] = reason;
        await channel.SendAsync(message);
        await channel.ExpectAsync("ok");
        try { await channel.SendAsync(new JsonObject { ["t"] = "bye" }); } catch (FerryException) { }
    }
}
