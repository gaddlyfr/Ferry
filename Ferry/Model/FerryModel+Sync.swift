import AppKit
import Foundation

// Ferry Sync: foldery synchronizowane z komputerami (część FerryModel).

extension FerryModel {
    // MARK: Synchronizacja

    /// Prowadzi strona z mniejszym id (PROTOCOL 6.3).
    func isSyncLeader(with peerID: String) -> Bool { identity.id < peerID }

    // MARK: Foldery synchronizowane (po jednym na komputer)

    func isSyncing(with peerID: String) -> Bool { syncPeerIDs.contains(peerID) }

    func syncState(for peerID: String) -> SyncPeerState { syncStates[peerID] ?? SyncPeerState() }

    func setSync(_ on: Bool, with device: DeviceItem) {
        if on {
            guard !syncPeerIDs.contains(device.id) else { return }
            syncPeerIDs.append(device.id)
            try? FileManager.default.createDirectory(at: syncFolder(for: device.id).root, withIntermediateDirectories: true)
            syncStates[device.id] = SyncPeerState()
        } else {
            syncPeerIDs.removeAll { $0 == device.id }
            syncStates[device.id] = nil
            syncSignatures[device.id] = nil
            // Po ponownym włączeniu pierwsza runda zaczyna od zera (bez starej bazy nic nie jest usuwane).
            try? FileManager.default.removeItem(at: basePath(device.id))
        }
    }

    /// Folder tego komputera: `~/Ferry Sync/<nazwa>` — nazwa ustalona raz (zmiana nazwy komputera nie przenosi plików).
    func syncFolder(for peerID: String) -> SyncFolder {
        if let folder = syncFolders[peerID] { return folder }
        let folder = SyncFolder(root: syncRoot.appending(path: syncFolderName(for: peerID), directoryHint: .isDirectory))
        syncFolders[peerID] = folder
        return folder
    }

    func syncFolderName(for peerID: String) -> String {
        if let name = syncFolderNames[peerID] { return name }
        let deviceName = store.peer(peerID)?.name ?? devices.first { $0.id == peerID }?.name ?? "Komputer"
        return syncFolderName(key: peerID, base: deviceName)
    }

    /// Nazwa folderu w `~/Ferry Sync` dla klucza (komputer albo „group:<id>”), ustalona raz i niepowtarzalna.
    func syncFolderName(key: String, base wanted: String) -> String {
        if let name = syncFolderNames[key] { return name }
        let peerID = key
        var base = FileNames.sanitize(wanted).replacingOccurrences(of: "/", with: " ").trimmingCharacters(in: .whitespaces)
        if base.isEmpty || base.hasPrefix(".") { base = "Komputer" }
        var name = base
        var number = 2
        while syncFolderNames.values.contains(name) {
            name = "\(base) \(number)"
            number += 1
        }
        syncFolderNames[peerID] = name
        defaults.set(syncFolderNames, forKey: "syncFolderNames")
        return name
    }

    /// Do 1.5: jeden komputer i cały `~/Ferry Sync`. Zawartość przenosimy do folderu tego komputera
    /// (ścieżki są względne, więc zapamiętana baza synchronizacji dalej pasuje).
    func migrateLegacySync() {
        guard let legacy = defaults.string(forKey: "syncPeerID") else { return }
        defaults.removeObject(forKey: "syncPeerID")
        if !syncPeerIDs.contains(legacy) { syncPeerIDs.append(legacy) }
        Self.moveLegacySyncContents(root: syncRoot, into: syncFolder(for: legacy).root)
    }

    /// Wszystko z `root` (poza folderem docelowym i .DS_Store) trafia do `target`; nic nie jest nadpisywane.
    nonisolated static func moveLegacySyncContents(root: URL, into target: URL, fileManager: FileManager = .default) {
        try? fileManager.createDirectory(at: target, withIntermediateDirectories: true)
        let items = (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for item in items where item.lastPathComponent != target.lastPathComponent && item.lastPathComponent != ".DS_Store" {
            let destination = target.appending(path: item.lastPathComponent)
            guard !fileManager.fileExists(atPath: destination.path) else { continue }
            try? fileManager.moveItem(at: item, to: destination)
        }
    }

    func basePath(_ peerID: String) -> URL { supportDirectory.appending(path: "sync-\(peerID).json") }

    func loadBase(_ peerID: String) -> [String: String] {
        guard let data = try? Data(contentsOf: basePath(peerID)),
              let base = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return base
    }

    func saveBase(_ base: [String: String], for peerID: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: base, options: [.sortedKeys]) else { return }
        try? data.write(to: basePath(peerID), options: .atomic)
    }

    /// Co 5 s, dla każdego komputera: zmiana w folderze → prowadzący synchronizuje, druga strona daje znać; prowadzący i tak co 30 s.
    func syncTick() {
        for peerID in syncPeerIDs { syncTick(peerID) }
        groupSyncTick()
    }

    /// Czy przejrzeć folder teraz: zgłoszona zmiana, pierwszy raz albo dawno — z FSEvents nie trzeba co 5 s.
    /// `requested` — prośba o rundę („Synchronizuj teraz”, szturchnięcie od drugiego komputera): zawsze od razu.
    func shouldScanSync(_ key: String, requested: Bool = false) -> Bool {
        ensureSyncWatcher()
        guard syncWatcher?.isRunning == true else { return true }
        guard requested || syncDirty.contains(key) || Date().timeIntervalSince(syncScannedAt[key] ?? .distantPast) >= Self.syncIdleScan else { return false }
        syncDirty.remove(key)
        syncScannedAt[key] = Date()
        return true
    }

    /// Nasłuch zmian w `~/Ferry Sync` (gdy jest co synchronizować i folder istnieje).
    private func ensureSyncWatcher() {
        let needed = !syncPeerIDs.isEmpty || !syncGroupIDs.isEmpty
        guard needed else {
            syncWatcher?.stop()
            syncWatcher = nil
            return
        }
        guard syncWatcher == nil, FileManager.default.fileExists(atPath: syncRoot.path) else { return }
        syncWatcher = FolderWatcher(root: syncRoot) { [weak self] in
            guard let self else { return }
            // Wszystkie foldery do sprawdzenia (przegląd z pamięcią sum jest tani), od razu, bez czekania na zegar.
            syncDirty.formUnion(syncPeerIDs)
            syncDirty.formUnion(syncGroupIDs.map { "group:\($0)" })
            syncTick()
        }
    }

    func syncTick(_ peerID: String) {
        guard !syncState(for: peerID).syncing, !syncSigning.contains(peerID),
              let device = devices.first(where: { $0.id == peerID }), device.online,
              shouldScanSync(peerID, requested: syncRequests.contains(peerID)) else { return }
        syncSigning.insert(peerID)
        let folder = syncFolder(for: peerID)
        Task {
            let signature = await folder.backgroundSignature()
            syncSigning.remove(peerID)
            guard syncPeerIDs.contains(peerID), !syncState(for: peerID).syncing,
                  let device = devices.first(where: { $0.id == peerID }), device.online else { return }
            applySyncSignature(signature, peerID: peerID, device: device)
        }
    }

    private func applySyncSignature(_ signature: String, peerID: String, device: DeviceItem) {
        let previous = syncSignatures[peerID]
        let changed = previous != nil && signature != previous
        syncSignatures[peerID] = signature
        if isSyncLeader(with: peerID) {
            if previous == nil || changed || syncRequests.contains(peerID)
                || Date().timeIntervalSince(lastSyncRounds[peerID] ?? .distantPast) > 30 { syncNow(peerID) }
        } else if changed, let (peer, host, port) = address(of: device) {
            Task { try? await node.pokeSync(peer, host: host, port: port) }
        }
    }

    /// Runda ze wszystkimi komputerami.
    func syncNow() {
        for peerID in syncPeerIDs { syncNow(peerID) }
    }

    /// Runda synchronizacji teraz (tylko prowadzący; druga strona prosi go przez poke).
    func syncNow(_ peerID: String) {
        guard syncPeerIDs.contains(peerID), !syncState(for: peerID).syncing, let device = devices.first(where: { $0.id == peerID }) else { return }
        guard isSyncLeader(with: peerID) else {
            if let (peer, host, port) = address(of: device) { Task { try? await node.pokeSync(peer, host: host, port: port) } }
            return
        }
        guard let (peer, host, port) = address(of: device) else { return }
        syncStates[peerID, default: SyncPeerState()].syncing = true
        syncRequests.remove(peerID)
        lastSyncRounds[peerID] = Date()
        let base = loadBase(peerID)
        let folder = syncFolder(for: peerID)
        // Pytanie: przy „Pytaj…” o każdą zmianę moich plików, a zawsze — gdy runda usunęłaby naraz wiele moich plików.
        let askAlways = confirmSyncChanges
        let approval: @Sendable ([SyncAction]) async -> Bool? = { [weak self] actions in
            let deletions = actions.count { if case .deleteLocal = $0 { true } else { false } }
            guard askAlways || deletions >= Self.massDeletion else { return true }
            guard let self else { return nil }
            return await self.syncDecision(for: peerID)
        }
        Task {
            defer { syncStates[peerID]?.syncing = false }
            do {
                let result = try await node.syncRound(with: peer, host: host, port: port, folder: folder, base: base, approval: approval)
                saveBase(result.base, for: peerID)
                syncStates[peerID]?.last = result.report
                syncStates[peerID]?.state = nil
                syncSignatures[peerID] = await folder.backgroundSignature()
            } catch let needs as FerryNode.SyncNeedsApproval {
                askSyncApproval(peerID: peerID, name: device.name, actions: needs.actions)
            } catch FerryError.remote(code: "paused", _) {
                notePausedByPeer(peerID)
                syncStates[peerID]?.state = FerryError.describe("paused")
            } catch FerryError.remote(code: "disabled", _) {
                syncStates[peerID]?.state = String(localized: "Na drugim komputerze wybierz ten komputer do synchronizacji.")
            } catch FerryError.remote(code: "unsupported", _) {
                syncStates[peerID]?.state = String(localized: "Drugi komputer ma starszą wersję Ferry — zaktualizuj go.")
            } catch {
                syncStates[peerID]?.state = error.localizedDescription
            }
        }
    }

    /// Decyzja użytkownika dla zmian od tego komputera, jeśli jeszcze obowiązuje (nil = trzeba zapytać).
    func syncDecision(for peerID: String) -> Bool? {
        guard let decision = syncDecisions[peerID], decision.until > Date() else { return nil }
        return decision.accept
    }

    /// Tyle usunięć moich plików w jednej rundzie = zawsze pytanie (zabezpieczenie przed masowym usunięciem).
    static let massDeletion = 20

    /// Prowadzący znalazł zmiany nadpisujące/usuwające moje pliki: pytanie (2 min), potem runda z decyzją.
    private func askSyncApproval(peerID: String, name: String, actions: [SyncAction]) {
        guard askingSync.insert(peerID).inserted else { return }
        let names = actions.prefix(3).map { ($0.path as NSString).lastPathComponent }.joined(separator: ", ")
        let more = actions.count > 3 ? String(localized: " i \(actions.count - 3) innych") : ""
        let deletions = actions.count { if case .deleteLocal = $0 { true } else { false } }
        let detail = deletions > 0 ? String(localized: "Zmiana lub usunięcie: \(names)\(more)") : String(localized: "Zmiana: \(names)\(more)")
        syncStates[peerID]?.state = String(localized: "Czekam na Twoją decyzję…")
        Task {
            let accept = await requestApproval(title: String(localized: "\(name) chce zmienić pliki w Ferry Sync"), detail: detail, timeout: 120)
            askingSync.remove(peerID)
            syncDecisions[peerID] = (accept, Date().addingTimeInterval(120))
            syncStates[peerID]?.state = nil
            syncRequests.insert(peerID)
            syncNow(peerID)
        }
    }

    /// Folder komputera albo cały `~/Ferry Sync`.
    func openSyncFolder(_ peerID: String? = nil) {
        let url = peerID.map { syncFolder(for: $0).root } ?? syncRoot
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }
}
