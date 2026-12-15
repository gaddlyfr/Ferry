import AppKit
import Foundation

// MARK: - Wspólny folder grupy (PROTOCOL 9.7)

/// Jeden folder `~/Ferry Sync/<grupa>` u każdego członka. Synchronizowany parami (każdy z każdym, prowadzi mniejsze id,
/// osobna baza dla każdej pary) — zmiana u jednego dochodzi do wszystkich.
extension FerryModel {
    func isGroupSyncing(_ groupID: String) -> Bool { syncGroupIDs.contains(groupID) }

    func groupSyncState(_ groupID: String) -> SyncPeerState { groupSyncStates[groupID] ?? SyncPeerState() }

    func groupSyncFolderName(_ group: FerryGroup) -> String {
        syncFolderName(key: "group:" + group.id, base: group.name)
    }

    func groupSyncFolder(_ groupID: String) -> SyncFolder? {
        guard let group = group(groupID) else { return nil }
        return SyncFolder(root: syncRoot.appending(path: groupSyncFolderName(group), directoryHint: .isDirectory))
    }

    func setGroupSync(_ on: Bool, for group: FerryGroup) {
        if on {
            guard !syncGroupIDs.contains(group.id) else { return }
            syncGroupIDs.append(group.id)
            if let folder = groupSyncFolder(group.id) {
                try? FileManager.default.createDirectory(at: folder.root, withIntermediateDirectories: true)
            }
            groupSyncStates[group.id] = SyncPeerState()
        } else {
            syncGroupIDs.removeAll { $0 == group.id }
            groupSyncStates[group.id] = nil
            groupSyncSignatures[group.id] = nil
            // Bazy par: po ponownym włączeniu pierwsza runda od zera (nic nie jest usuwane).
            for peer in store.all where peer.groupIDs.contains(group.id) {
                try? FileManager.default.removeItem(at: basePath(Self.groupSyncKey(group.id, peer.id)))
            }
        }
    }

    func openGroupSyncFolder(_ group: FerryGroup) {
        guard let folder = groupSyncFolder(group.id) else { return }
        try? FileManager.default.createDirectory(at: folder.root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder.root)
    }

    nonisolated static func groupSyncKey(_ groupID: String, _ peerID: String) -> String { "group-\(groupID)-\(peerID)" }

    /// Członkowie grupy w sieci, z którymi folder się synchronizuje.
    private func groupSyncPeers(_ groupID: String) -> [DeviceItem] {
        devices.filter { device in
            device.paired && device.online && (store.peer(device.id)?.groupIDs.contains(groupID) ?? false)
        }
    }

    /// Co 5 s: zmiana w folderze grupy → prowadzący rundy z członkami, nieprowadzący daje znać; prowadzący i tak co 30 s.
    func groupSyncTick() {
        for groupID in syncGroupIDs where !groupSyncSigning.contains(groupID) {
            let requested = groupSyncPeers(groupID).contains { groupSyncRequests.contains(Self.groupSyncKey(groupID, $0.id)) }
            guard let folder = groupSyncFolder(groupID), shouldScanSync("group:\(groupID)", requested: requested) else { continue }
            groupSyncSigning.insert(groupID)
            Task {
                let signature = await folder.backgroundSignature()
                groupSyncSigning.remove(groupID)
                guard syncGroupIDs.contains(groupID) else { return }
                applyGroupSyncSignature(signature, groupID: groupID)
            }
        }
    }

    private func applyGroupSyncSignature(_ signature: String, groupID: String) {
        let previous = groupSyncSignatures[groupID]
        let changed = previous != nil && signature != previous
        groupSyncSignatures[groupID] = signature
        for device in groupSyncPeers(groupID) {
            let key = Self.groupSyncKey(groupID, device.id)
            if isSyncLeader(with: device.id) {
                if previous == nil || changed || groupSyncRequests.contains(key)
                    || Date().timeIntervalSince(groupSyncLast[key] ?? .distantPast) > 30 {
                    groupSyncRound(groupID, with: device)
                }
            } else if changed, let (peer, host, port) = address(of: device) {
                Task { try? await node.pokeSync(peer, host: host, port: port, group: groupID) }
            }
        }
    }

    /// Runda folderu grupy z jednym członkiem (tylko prowadzący pary).
    func groupSyncRound(_ groupID: String, with device: DeviceItem) {
        let key = Self.groupSyncKey(groupID, device.id)
        guard !groupSyncRunning.contains(key), let folder = groupSyncFolder(groupID),
              let (peer, host, port) = address(of: device) else { return }
        groupSyncRunning.insert(key)
        groupSyncRequests.remove(key)
        groupSyncLast[key] = Date()
        groupSyncStates[groupID, default: SyncPeerState()].syncing = true
        let base = loadBase(key)
        let askAlways = confirmSyncChanges
        let decision = groupSyncDecisions[key].flatMap { $0.until > Date() ? $0.accept : nil }
        let approval: @Sendable ([SyncAction]) async -> Bool? = { actions in
            let deletions = actions.count { if case .deleteLocal = $0 { true } else { false } }
            guard askAlways || deletions >= Self.massDeletion else { return true }
            return decision
        }
        Task {
            defer {
                groupSyncRunning.remove(key)
                groupSyncStates[groupID]?.syncing = groupSyncRunning.contains { $0.hasPrefix("group-\(groupID)-") }
            }
            do {
                let result = try await node.syncRound(with: peer, host: host, port: port, folder: folder, base: base, group: groupID,
                                                      approval: approval)
                saveBase(result.base, for: key)
                groupSyncStates[groupID]?.last = result.report
                groupSyncStates[groupID]?.state = nil
            } catch let needs as FerryNode.SyncNeedsApproval {
                askGroupSyncApproval(groupID, device: device, actions: needs.actions)
            } catch FerryError.remote(code: "disabled", _) {
                groupSyncStates[groupID]?.state = String(localized: "\(device.name): włącz tam wspólny folder tej grupy.")
            } catch FerryError.remote(code: "unsupported", _) {
                groupSyncStates[groupID]?.state = String(localized: "\(device.name) ma starszą wersję Ferry — zaktualizuj go.")
            } catch {
                groupSyncStates[groupID]?.state = "\(device.name): \(describe(error, peerID: device.id))"
            }
        }
    }

    private func askGroupSyncApproval(_ groupID: String, device: DeviceItem, actions: [SyncAction]) {
        let key = Self.groupSyncKey(groupID, device.id)
        let names = actions.prefix(3).map { ($0.path as NSString).lastPathComponent }.joined(separator: ", ")
        let more = actions.count > 3 ? String(localized: " i \(actions.count - 3) innych") : ""
        let groupName = group(groupID)?.name ?? ""
        groupSyncStates[groupID]?.state = String(localized: "Czekam na Twoją decyzję…")
        Task {
            let accept = await requestApproval(title: String(localized: "\(device.name) chce zmienić pliki w folderze grupy „\(groupName)”"),
                                               detail: String(localized: "Zmiana lub usunięcie: \(names)\(more)"), timeout: 120)
            groupSyncDecisions[key] = (accept, Date().addingTimeInterval(120))
            groupSyncStates[groupID]?.state = nil
            groupSyncRequests.insert(key)
            groupSyncRound(groupID, with: device)
        }
    }

    /// Strona odpowiadająca: folder grupy, gdy tu włączony, a komputer jest w tej grupie.
    func groupSyncFolder(_ groupID: String, for peer: PairedPeer) -> SyncFolder? {
        guard syncGroupIDs.contains(groupID), store.peer(peer.id)?.groupIDs.contains(groupID) == true else { return nil }
        return groupSyncFolder(groupID)
    }

    func groupSyncPoked(by peer: PairedPeer, group groupID: String) {
        guard syncGroupIDs.contains(groupID), let device = devices.first(where: { $0.id == peer.id }) else { return }
        groupSyncRequests.insert(Self.groupSyncKey(groupID, peer.id))
        if isSyncLeader(with: peer.id) { groupSyncRound(groupID, with: device) }
    }
}
