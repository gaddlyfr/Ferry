import CryptoKit
import Foundation

/// Wynik jednej rundy synchronizacji (do pokazania w menu).
struct SyncReport: Equatable, Sendable {
    var pulled = 0
    var pushed = 0
    var deleted = 0
    var conflicts = 0
    var date = Date()

    var isEmpty: Bool { pulled + pushed + deleted + conflicts == 0 }
}

// MARK: - Folder synchronizowany (PROTOCOL 6.3)

extension FerryNode {
    static let syncPageSize = 2000

    /// Strona odpowiadająca: lista, pobranie, zapis, usunięcie, „zmieniło się”. Zwraca true, jeśli to była wiadomość sync.
    func serveSync(_ type: String, json: [String: Any], session: Session, peer: PairedPeer) async throws -> Bool {
        guard type.hasPrefix("sync-") else { return false }
        let channel = session.channel
        // Folder grupy (PROTOCOL 9.7), gdy wiadomość ma pole „group”; inaczej folder tego komputera.
        let group = session.has(Caps.groupSync) ? (json["group"] as? String)?.lowercased() : nil
        guard session.has(Caps.sync),
              let folder = await MainActor.run(body: {
                  group.map { delegate?.node(self, groupSyncFolder: $0, for: peer) } ?? delegate?.node(self, syncFolderFor: peer)
              }) else {
            try await channel.send(["t": "error", "code": "disabled"])
            if type == "sync-put" { throw FerryError.remote(code: "disabled", message: nil) } // dane pliku zostały by w kanale
            return true
        }
        switch type {
        case "sync-list":
            let entries = folder.scan()
            try await sendList(entries, skipped: folder.skipped, on: channel)
        case "sync-get":
            guard let path = json["path"] as? String, let url = folder.url(for: path),
                  FileManager.default.fileExists(atPath: url.path) else {
                try await channel.send(["t": "error", "code": "missing"])
                return true
            }
            try await sendSyncFile(url, path: path, on: channel)
        case "sync-put":
            guard let path = json["path"] as? String, let size = (json["size"] as? NSNumber)?.int64Value, size >= 0 else {
                throw FerryError.protocolViolation("sync-put")
            }
            let mtime = (json["mtime"] as? NSNumber)?.doubleValue
            if let url = folder.url(for: path), FileManager.default.fileExists(atPath: url.path),
               await !approveSyncChange(path, deletion: false, peer: peer, session: session) {
                // Odmowa: plik nie jest zapisywany, „ok” dla prowadzącego — w następnej rundzie wyjdzie konflikt
                // i obie wersje zostaną (moja nie ginie).
                try await drainFile(on: channel)
                try await channel.send(["t": "ok"])
                return true
            }
            do {
                try await receiveSyncFile(path: path, size: size, mtime: mtime, into: folder, on: channel)
                try await channel.send(["t": "ok"])
            } catch let FileReceiver.Failure.code(code) {
                try await channel.send(["t": "error", "code": code])
            }
        case "sync-delete":
            guard let path = json["path"] as? String else { throw FerryError.protocolViolation("sync-delete") }
            // Odmowa: plik zostaje — w następnej rundzie wróci na drugą stronę.
            if await approveSyncChange(path, deletion: true, peer: peer, session: session) { folder.delete(path) }
            try await channel.send(["t": "ok"])
        case "sync-poke":
            try await channel.send(["t": "ok"])
            await MainActor.run {
                if let group { delegate?.node(self, groupSyncPokedBy: peer, group: group) } else { delegate?.node(self, syncPokedBy: peer) }
            }
        default:
            throw FerryError.protocolViolation("nieznana wiadomość \(type)")
        }
        return true
    }

    /// `skipped` (od 2.0, PROTOCOL 6.3): pliki i foldery, których nie dało się odczytać — na ostatniej stronie listy.
    private func sendList(_ entries: [String: SyncEntry], skipped: Set<String> = [], on channel: SecureChannel) async throws {
        let sorted = entries.values.sorted { $0.path < $1.path }
        var index = 0
        repeat {
            let page = sorted[index..<min(index + Self.syncPageSize, sorted.count)]
            index += page.count
            var message: [String: Any] = ["t": "sync-list", "files": page.map(\.json), "more": index < sorted.count]
            if index >= sorted.count, !skipped.isEmpty { message["skipped"] = Array(skipped.sorted().prefix(Self.syncPageSize)) }
            try await channel.send(message)
        } while index < sorted.count
    }

    private func receiveList(on channel: SecureChannel) async throws -> (entries: [String: SyncEntry], skipped: Set<String>) {
        var result: [String: SyncEntry] = [:]
        var skipped: Set<String> = []
        while true {
            let page = try await channel.expect("sync-list")
            for case let item as [String: Any] in page["files"] as? [Any] ?? [] {
                if let entry = SyncEntry(json: item) { result[entry.path] = entry }
            }
            for case let path as String in page["skipped"] as? [Any] ?? [] where !path.isEmpty && path.count <= 1024 {
                skipped.insert(path)
            }
            if page["more"] as? Bool != true { return (result, skipped) }
        }
    }

    /// Wysyła plik: `file` + kawałki + `file-end` (tak samo dla sync-get i sync-put).
    private func sendSyncFile(_ url: URL, path: String, on channel: SecureChannel, header: [String: Any]? = nil) async throws {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = Int64(values.fileSize ?? 0)
        let mtime = (values.contentModificationDate ?? Date()).timeIntervalSince1970
        var message = header ?? ["t": "file", "name": path]
        message["size"] = size
        message["mtime"] = mtime
        try await channel.send(message)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var remaining = size
        while remaining > 0 {
            let data = try handle.read(upToCount: Int(min(Int64(Self.chunkSize), remaining))) ?? Data()
            guard !data.isEmpty else { throw FerryError.protocolViolation("plik się zmienił w trakcie wysyłania") }
            hasher.update(data: data)
            channel.channel.setTimeout(30)
            try await channel.send(chunk: data)
            remaining -= Int64(data.count)
        }
        try await channel.send(["t": "file-end", "sha256": hasher.finalize().map { String(format: "%02x", $0) }.joined()])
    }

    /// Odbiera kawałki i `file-end` prosto do folderu synchronizowanego (dokładnie pod `path`).
    private func receiveSyncFile(path: String, size: Int64, mtime: Double?, into folder: SyncFolder, on channel: SecureChannel) async throws {
        guard let target = folder.url(for: path) else {
            // Dane i tak przyjdą — odczytujemy je, żeby kanał został w porządku.
            try await drainFile(on: channel)
            throw FileReceiver.Failure.code("bad-name")
        }
        let receiver = FileReceiver(directory: folder.root, transferID: UUID(), peerName: "")
        defer { receiver.abort() }
        // Błąd zapisu u nas: resztę danych i tak odczytujemy — kanał zostaje w porządku i runda idzie dalej
        // (wcześniej pozostałe kawałki zrywały całe połączenie).
        do {
            try receiver.begin(name: path, size: size, destination: .exact(target, modified: mtime.map { Date(timeIntervalSince1970: $0) }))
        } catch let failure as FileReceiver.Failure {
            try await drainFile(on: channel)
            throw failure
        }
        while true {
            channel.channel.setTimeout(30)
            switch try await channel.receive() {
            case let .chunk(data):
                do {
                    try receiver.append(data)
                } catch let failure as FileReceiver.Failure {
                    try await drainFile(on: channel)
                    throw failure
                }
            case let .message(json) where json["t"] as? String == "file-end":
                try receiver.finish(sha256: json["sha256"] as? String ?? "")
                return
            default:
                throw FerryError.protocolViolation("oczekiwano danych pliku")
            }
        }
    }

    private func drainFile(on channel: SecureChannel) async throws {
        while true {
            if case let .message(json) = try await channel.receive(), json["t"] as? String == "file-end" { return }
        }
    }

    private func approveSyncChange(_ path: String, deletion: Bool, peer: PairedPeer, session: Session) async -> Bool {
        let delegate = await MainActor.run { self.delegate }
        // Prowadzący bez `wait` czeka na „ok” 60 s.
        return await waitForDecision(on: session, short: 55) { timeout in
            await delegate?.node(self, approveSyncChange: path, deletion: deletion, from: peer, timeout: timeout) ?? true
        }
    }

    /// Runda wymaga decyzji użytkownika (zmiany nadpisujące albo usuwające jego pliki) — pytamy bez otwartego połączenia.
    struct SyncNeedsApproval: Error {
        let actions: [SyncAction]
    }

    /// Prowadzący: jedna runda synchronizacji z `peer`. Zwraca nową bazę i raport.
    /// `approval`: nil = bez pytania; true/false = decyzja użytkownika; brak decyzji (closure zwraca nil) → `SyncNeedsApproval`.
    /// `group` — folder grupy (PROTOCOL 9.7): pole „group” w każdej wiadomości sync.
    func syncRound(with peer: PairedPeer, host: String, port: UInt16, folder: SyncFolder, base: [String: String],
                   group: String? = nil,
                   approval: (@Sendable ([SyncAction]) async -> Bool?)? = nil) async throws -> (base: [String: String], report: SyncReport) {
        let session = try await openSession(to: peer, host: host, port: port)
        defer { session.channel.close() }
        let channel = session.channel
        guard session.has(Caps.sync), group == nil || session.has(Caps.groupSync) else {
            throw FerryError.remote(code: "unsupported", message: nil)
        }
        let scope: [String: Any] = group.map { ["group": $0] } ?? [:]
        channel.channel.setTimeout(60)
        try await channel.send(["t": "sync-list"].merging(scope) { a, _ in a })
        let (remote, remoteSkipped) = try await receiveList(on: channel)
        let local = folder.scan()
        let skipped = folder.skipped.union(remoteSkipped)
        let localHashes = local.mapValues(\.sha256), remoteHashes = remote.mapValues(\.sha256)
        var actions = SyncPlanner.protectVanishedFolder(SyncPlanner.plan(local: localHashes, remote: remoteHashes, base: base),
                                                        local: localHashes, remote: remoteHashes, base: base)
        actions = SyncPlanner.withoutSkipped(actions, skipped: skipped)
        let localPaths = Set(local.keys)
        let risky = SyncPlanner.risky(actions, local: localPaths)
        if let approval, !risky.isEmpty {
            guard let accepted = await approval(risky) else {
                try? await channel.send(["t": "bye"])
                throw SyncNeedsApproval(actions: risky)
            }
            if !accepted { actions = SyncPlanner.keepLocal(actions, local: localPaths) }
        }
        var report = SyncReport()
        for action in actions {
            channel.channel.setTimeout(60)
            switch action {
            case let .pull(path):
                try await pull(path, from: channel, into: folder, scope: scope)
                report.pulled += 1
            case let .push(path):
                try await push(path, from: folder, on: channel, scope: scope)
                report.pushed += 1
            case let .deleteLocal(path):
                folder.delete(path)
                report.deleted += 1
            case let .deleteRemote(path):
                try await channel.send(["t": "sync-delete", "path": path].merging(scope) { a, _ in a })
                _ = try await channel.expectReply("ok", timeout: 60)
                report.deleted += 1
            case let .conflict(path):
                let copy = SyncPlanner.conflictName(path, device: identity.name)
                try folder.move(path, to: copy)
                try await push(copy, from: folder, on: channel, scope: scope)
                try await pull(path, from: channel, into: folder, scope: scope)
                report.conflicts += 1
            }
        }
        // Baza = to, co teraz jest takie samo po obu stronach.
        try await channel.send(["t": "sync-list"].merging(scope) { a, _ in a })
        let (remoteAfter, remoteSkippedAfter) = try await receiveList(on: channel)
        let localAfter = folder.scan()
        let newBase = SyncPlanner.base(local: localAfter.mapValues(\.sha256), remote: remoteAfter.mapValues(\.sha256), previous: base,
                                       skipped: folder.skipped.union(remoteSkippedAfter))
        try? await channel.send(["t": "bye"])
        return (newBase, report)
    }

    private func pull(_ path: String, from channel: SecureChannel, into folder: SyncFolder, scope: [String: Any] = [:]) async throws {
        try await channel.send(["t": "sync-get", "path": path].merging(scope) { a, _ in a })
        let header = try await channel.expect("file")
        guard let size = (header["size"] as? NSNumber)?.int64Value else { throw FerryError.protocolViolation("file") }
        do {
            try await receiveSyncFile(path: path, size: size, mtime: (header["mtime"] as? NSNumber)?.doubleValue, into: folder, on: channel)
        } catch FileReceiver.Failure.code("bad-name") {
            // Nazwa niedozwolona u nas — pomijamy plik, reszta synchronizacji idzie dalej.
        }
    }

    private func push(_ path: String, from folder: SyncFolder, on channel: SecureChannel, scope: [String: Any] = [:]) async throws {
        guard let url = folder.url(for: path) else { return }
        try await sendSyncFile(url, path: path, on: channel, header: ["t": "sync-put", "path": path].merging(scope) { a, _ in a })
        _ = try await channel.expectReply("ok", timeout: 60)
    }

    /// Strona nieprowadząca: „u mnie coś się zmieniło”.
    func pokeSync(_ peer: PairedPeer, host: String, port: UInt16, group: String? = nil) async throws {
        let session = try await openSession(to: peer, host: host, port: port)
        defer { session.channel.close() }
        guard session.has(Caps.sync), group == nil || session.has(Caps.groupSync) else { return }
        var message: [String: Any] = ["t": "sync-poke"]
        if let group { message["group"] = group }
        try await session.channel.send(message)
        _ = try await session.channel.expect("ok")
        try? await session.channel.send(["t": "bye"])
    }

}
