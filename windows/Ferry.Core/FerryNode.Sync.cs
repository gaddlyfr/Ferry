using System.Security.Cryptography;
using System.Text.Json.Nodes;

namespace Ferry.Core;

/// <summary>Folder synchronizowany (PROTOCOL 6.3).</summary>
public sealed partial class FerryNode
{
    public const int SyncPageSize = 2000;

    /// <summary>Strona odpowiadająca: lista, pobranie, zapis, usunięcie, „zmieniło się”. true = to była wiadomość sync.</summary>
    private async Task<bool> ServeSyncAsync(string type, JsonObject message, Session session, PairedPeer peer)
    {
        if (!type.StartsWith("sync-")) return false;
        var channel = session.Channel;
        // Folder grupy (PROTOCOL 9.7), gdy wiadomość ma pole „group”; inaczej folder tego komputera.
        var group = session.Has(Caps.GroupSync) ? Str(message, "group")?.ToLowerInvariant() : null;
        var folder = !session.Has(Caps.Sync) ? null : group != null ? host.GroupSyncFolderFor(group, peer) : host.SyncFolderFor(peer);
        if (folder == null)
        {
            await channel.SendAsync(Error("disabled"));
            if (type == "sync-put") throw new FerryException(FerryError.Remote, "disabled"); // dane pliku zostałyby w kanale
            return true;
        }
        switch (type)
        {
            case "sync-list":
                var entries = folder.Scan();
                await SendListAsync(entries, channel, folder.Skipped);
                break;
            case "sync-get":
            {
                var path = Str(message, "path");
                var full = path != null ? folder.PathFor(path) : null;
                if (full == null || !File.Exists(full)) { await channel.SendAsync(Error("missing")); break; }
                await SendSyncFileAsync(full, new JsonObject { ["t"] = "file", ["name"] = path }, channel);
                break;
            }
            case "sync-put":
            {
                var path = Str(message, "path") ?? throw new FerryException(FerryError.Protocol, "sync-put");
                var size = Long(message, "size");
                if (size < 0) throw new FerryException(FerryError.Protocol, "sync-put");
                double? mtime = FerryNode.Double(message, "mtime");
                if (folder.PathFor(path) is { } existing && File.Exists(existing)
                    && !await ApproveSyncChangeAsync(path, false, peer, session))
                {
                    // Odmowa: plik nie jest zapisywany, „ok” dla prowadzącego — w następnej rundzie wyjdzie konflikt (moja wersja nie ginie).
                    await DrainFileAsync(channel);
                    await channel.SendAsync(Ok());
                    break;
                }
                try
                {
                    await ReceiveSyncFileAsync(path, size, mtime, folder, channel);
                    await channel.SendAsync(Ok());
                }
                catch (FileReceiver.Failure failure)
                {
                    await channel.SendAsync(Error(failure.Code));
                }
                break;
            }
            case "sync-delete":
            {
                var path = Str(message, "path") ?? throw new FerryException(FerryError.Protocol, "sync-delete");
                // Odmowa: plik zostaje — w następnej rundzie wróci na drugą stronę.
                if (await ApproveSyncChangeAsync(path, true, peer, session)) folder.Delete(path);
                await channel.SendAsync(Ok());
                break;
            }
            case "sync-poke":
                await channel.SendAsync(Ok());
                if (group != null) host.GroupSyncPoked(peer, group); else host.SyncPoked(peer);
                break;
            default:
                throw new FerryException(FerryError.Protocol, $"nieznana wiadomość {type}");
        }
        return true;
    }

    /// <summary><paramref name="skipped"/> (od 2.0, PROTOCOL 6.3): pliki i foldery, których nie dało się odczytać — na ostatniej stronie listy.</summary>
    private static async Task SendListAsync(Dictionary<string, SyncEntry> entries, SecureChannel channel, IReadOnlySet<string>? skipped = null)
    {
        var sorted = entries.Values.OrderBy(e => e.Path, StringComparer.Ordinal).ToList();
        int index = 0;
        do
        {
            var page = sorted.Skip(index).Take(SyncPageSize).ToList();
            index += page.Count;
            var message = new JsonObject
            {
                ["t"] = "sync-list",
                ["files"] = new JsonArray(page.Select(e => (JsonNode)e.ToJson()).ToArray()),
                ["more"] = index < sorted.Count,
            };
            if (index >= sorted.Count && skipped is { Count: > 0 })
                message["skipped"] = new JsonArray(skipped.Order(StringComparer.Ordinal).Take(SyncPageSize).Select(p => (JsonNode)p).ToArray());
            await channel.SendAsync(message);
        } while (index < sorted.Count);
    }

    private static async Task<(Dictionary<string, SyncEntry> Entries, HashSet<string> Skipped)> ReceiveListAsync(SecureChannel channel)
    {
        var result = new Dictionary<string, SyncEntry>();
        var skipped = new HashSet<string>();
        while (true)
        {
            var page = await channel.ExpectAsync("sync-list");
            if (page["files"] is JsonArray files)
                foreach (var item in files)
                    if (item is JsonObject json && SyncEntry.Parse(json) is { } entry) result[entry.Path] = entry;
            if (page["skipped"] is JsonArray list)
                foreach (var item in list)
                    if (item is JsonValue v && v.TryGetValue<string>(out var path) && path.Length is > 0 and <= 1024) skipped.Add(path);
            if (!(page["more"] is JsonValue more && more.TryGetValue<bool>(out var m) && m)) return (result, skipped);
        }
    }

    /// <summary>Wysyła plik: nagłówek + kawałki + file-end (sync-get i sync-put).</summary>
    private static async Task SendSyncFileAsync(string full, JsonObject header, SecureChannel channel)
    {
        var info = new FileInfo(full);
        header["size"] = info.Length;
        header["mtime"] = SyncFolder.ToMtime(info.LastWriteTimeUtc);
        await channel.SendAsync(header);
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        var buffer = new byte[ChunkSize];
        await using (var stream = new FileStream(full, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 1 << 16, true))
        {
            long remaining = info.Length;
            while (remaining > 0)
            {
                int read = await stream.ReadAsync(buffer.AsMemory(0, (int)Math.Min(ChunkSize, remaining)));
                if (read == 0) throw new FerryException(FerryError.Protocol, "plik się zmienił w trakcie wysyłania");
                hash.AppendData(buffer, 0, read);
                channel.Frames.SetTimeout(TimeSpan.FromSeconds(30));
                await channel.SendChunkAsync(buffer.AsSpan(0, read));
                remaining -= read;
            }
        }
        await channel.SendAsync(new JsonObject { ["t"] = "file-end", ["sha256"] = FerryCrypto.Hex(hash.GetHashAndReset()) });
    }

    /// <summary>Odbiera kawałki i file-end prosto do folderu synchronizowanego.</summary>
    private static async Task ReceiveSyncFileAsync(string path, long size, double? mtime, SyncFolder folder, SecureChannel channel)
    {
        var target = folder.PathFor(path);
        if (target == null)
        {
            // Dane i tak przyjdą — odczytujemy je, żeby kanał został w porządku.
            while ((await channel.ReceiveAsync()).Type != "file-end") { }
            throw new FileReceiver.Failure("bad-name");
        }
        using var receiver = new FileReceiver(folder.Root, Guid.NewGuid(), "");
        // Błąd zapisu u nas: resztę danych i tak odczytujemy — kanał zostaje w porządku i runda idzie dalej
        // (wcześniej pozostałe kawałki zrywały całe połączenie).
        try
        {
            receiver.Begin(path, size, exactTarget: target, modified: mtime is { } m ? SyncFolder.FromMtime(m) : null);
        }
        catch (FileReceiver.Failure)
        {
            while ((await channel.ReceiveAsync()).Type != "file-end") { }
            throw;
        }
        while (true)
        {
            channel.Frames.SetTimeout(TimeSpan.FromSeconds(30));
            var incoming = await channel.ReceiveAsync();
            if (incoming.Chunk is { } chunk)
            {
                try { receiver.Append(chunk); }
                catch (FileReceiver.Failure)
                {
                    while ((await channel.ReceiveAsync()).Type != "file-end") { }
                    throw;
                }
            }
            else if (incoming.Type == "file-end")
            {
                receiver.Finish(Str(incoming.Message!, "sha256") ?? "");
                return;
            }
            else throw new FerryException(FerryError.Protocol, "oczekiwano danych pliku");
        }
    }

    private static async Task DrainFileAsync(SecureChannel channel)
    {
        while (true)
        {
            channel.Frames.SetTimeout(TimeSpan.FromSeconds(30));
            if ((await channel.ReceiveAsync()).Type == "file-end") return;
        }
    }

    private Task<bool> ApproveSyncChangeAsync(string path, bool deletion, PairedPeer peer, Session session) =>
        // Prowadzący bez „wait” czeka na „ok” 60 s.
        WaitForDecisionAsync(session, SyncApprovalTimeout, t => host.ApproveSyncChangeAsync(path, deletion, peer, t));

    /// <summary>Prowadzący: jedna runda synchronizacji. Zwraca nową bazę i raport.
    /// <paramref name="approval"/>: null = bez pytania; true/false = decyzja użytkownika; brak decyzji (null z funkcji) →
    /// <see cref="SyncNeedsApprovalException"/> — runda kończy się przed zmianami, pytamy bez otwartego połączenia (PROTOCOL 8.2).</summary>
    /// <paramref name="group"/> — folder grupy (PROTOCOL 9.7): pole „group” w każdej wiadomości sync.
    public async Task<(Dictionary<string, string> Base, SyncReport Report)> SyncRoundAsync(PairedPeer peer, string remoteHost, int port,
        SyncFolder folder, IReadOnlyDictionary<string, string> @base, Func<List<SyncAction>, bool?>? approval = null, string? group = null)
    {
        var session = await OpenSessionAsync(peer, remoteHost, port);
        using var channel = session.Channel;
        if (!session.Has(Caps.Sync) || group != null && !session.Has(Caps.GroupSync)) throw new FerryException(FerryError.Remote, "unsupported");
        JsonObject M(JsonObject m) { if (group != null) m["group"] = group; return m; }
        channel.Frames.SetTimeout(TimeSpan.FromSeconds(60));
        await channel.SendAsync(M(new JsonObject { ["t"] = "sync-list" }));
        var (remote, remoteSkipped) = await ReceiveListAsync(channel);
        var local = folder.Scan();
        var skipped = new HashSet<string>(folder.Skipped);
        skipped.UnionWith(remoteSkipped);
        var localHashes = local.ToDictionary(p => p.Key, p => p.Value.Sha256);
        var remoteHashes = remote.ToDictionary(p => p.Key, p => p.Value.Sha256);
        var actions = SyncPlanner.WithoutSkipped(
            SyncPlanner.ProtectVanishedFolder(SyncPlanner.Plan(localHashes, remoteHashes, @base), localHashes, remoteHashes, @base), skipped);
        var localPaths = local.Keys.ToHashSet();
        var risky = SyncPlanner.Risky(actions, localPaths);
        if (approval != null && risky.Count > 0)
        {
            if (approval(risky) is not { } accepted)
            {
                try { await channel.SendAsync(new JsonObject { ["t"] = "bye" }); } catch (FerryException) { }
                throw new SyncNeedsApprovalException(risky);
            }
            if (!accepted) actions = SyncPlanner.KeepLocal(actions, localPaths);
        }
        int pulled = 0, pushed = 0, deleted = 0, conflicts = 0;
        foreach (var action in actions)
        {
            channel.Frames.SetTimeout(TimeSpan.FromSeconds(60));
            switch (action.Kind)
            {
                case SyncKind.Pull: await PullAsync(action.Path, channel, folder, group); pulled++; break;
                case SyncKind.Push: await PushAsync(action.Path, folder, channel, group); pushed++; break;
                case SyncKind.DeleteLocal: folder.Delete(action.Path); deleted++; break;
                case SyncKind.DeleteRemote:
                    await channel.SendAsync(M(new JsonObject { ["t"] = "sync-delete", ["path"] = action.Path }));
                    await channel.ExpectReplyAsync("ok", TimeSpan.FromSeconds(60));
                    deleted++;
                    break;
                case SyncKind.Conflict:
                    var copy = SyncPlanner.ConflictName(action.Path, Identity.Name);
                    folder.Move(action.Path, copy);
                    await PushAsync(copy, folder, channel, group);
                    await PullAsync(action.Path, channel, folder, group);
                    conflicts++;
                    break;
            }
        }
        await channel.SendAsync(M(new JsonObject { ["t"] = "sync-list" }));
        var (remoteAfter, remoteSkippedAfter) = await ReceiveListAsync(channel);
        var localAfter = folder.Scan();
        var skippedAfter = new HashSet<string>(folder.Skipped);
        skippedAfter.UnionWith(remoteSkippedAfter);
        var newBase = SyncPlanner.Base(localAfter.ToDictionary(p => p.Key, p => p.Value.Sha256), remoteAfter.ToDictionary(p => p.Key, p => p.Value.Sha256),
            @base, skippedAfter);
        try { await channel.SendAsync(new JsonObject { ["t"] = "bye" }); } catch (FerryException) { }
        return (newBase, new SyncReport(pulled, pushed, deleted, conflicts));
    }

    private static JsonObject Scoped(JsonObject message, string? group)
    {
        if (group != null) message["group"] = group;
        return message;
    }

    private static async Task PullAsync(string path, SecureChannel channel, SyncFolder folder, string? group = null)
    {
        await channel.SendAsync(Scoped(new JsonObject { ["t"] = "sync-get", ["path"] = path }, group));
        var header = await channel.ExpectAsync("file");
        double? mtime = FerryNode.Double(header, "mtime");
        try
        {
            await ReceiveSyncFileAsync(path, Long(header, "size"), mtime, folder, channel);
        }
        catch (FileReceiver.Failure f) when (f.Code == "bad-name")
        {
            // Nazwa niedozwolona u nas — pomijamy plik.
        }
    }

    private static async Task PushAsync(string path, SyncFolder folder, SecureChannel channel, string? group = null)
    {
        var full = folder.PathFor(path);
        if (full == null) return;
        await SendSyncFileAsync(full, Scoped(new JsonObject { ["t"] = "sync-put", ["path"] = path }, group), channel);
        await channel.ExpectReplyAsync("ok", TimeSpan.FromSeconds(60));
    }

    /// <summary>Strona nieprowadząca: „u mnie coś się zmieniło”.</summary>
    public async Task PokeSyncAsync(PairedPeer peer, string remoteHost, int port, string? group = null)
    {
        var session = await OpenSessionAsync(peer, remoteHost, port);
        using var channel = session.Channel;
        if (!session.Has(Caps.Sync) || group != null && !session.Has(Caps.GroupSync)) return;
        await channel.SendAsync(Scoped(new JsonObject { ["t"] = "sync-poke" }, group));
        await channel.ExpectAsync("ok");
        try { await channel.SendAsync(new JsonObject { ["t"] = "bye" }); } catch (FerryException) { }
    }
}
