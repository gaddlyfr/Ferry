import Foundation

// MARK: - Ekran w grupie (PROTOCOL 9.8)

/// Nadawanie ekranu grupie (członkowie mogą oglądać, dostają „X nadaje”) i sterowanie w grupie.
extension FerryModel {
    func isStreaming(to groupID: String) -> Bool { streamingGroupIDs.contains(groupID) }

    /// Co wolno komputerowi z tych grup: nadawanie = oglądanie, „pozwól sterować” = oglądanie i sterowanie.
    nonisolated static func groupAccess(peerGroups: [String], streaming: Set<String>, control: Set<String>) -> (view: Bool, control: Bool) {
        let canControl = peerGroups.contains { control.contains($0) }
        return (canControl || peerGroups.contains { streaming.contains($0) }, canControl)
    }

    func allowsGroupControl(_ groupID: String) -> Bool { groupControlIDs.contains(groupID) }

    /// Kto teraz nadaje ekran tej grupie (tylko komputery w sieci).
    func streamers(in groupID: String) -> [DeviceItem] {
        let ids = liveStreams[groupID] ?? []
        return devices.filter { ids.contains($0.id) && $0.online && $0.paired }
    }

    func setStreaming(_ on: Bool, to group: FerryGroup) {
        if on {
            if !RemotePermissions.canCaptureScreen { RemotePermissions.requestScreenCapture() }
            streamingGroupIDs.insert(group.id)
            announceStreams()
        } else {
            streamingGroupIDs.remove(group.id)
            let announced = streamAnnounced.filter { $0.hasPrefix(group.id + ":") }
            streamAnnounced.subtract(announced)
            for key in announced {
                let peerID = String(key.dropFirst(group.id.count + 1))
                tellStream(group.id, on: false, peerID: peerID)
            }
        }
    }

    func setGroupControl(_ on: Bool, for group: FerryGroup) {
        if on {
            if !RemotePermissions.canCaptureScreen { RemotePermissions.requestScreenCapture() }
            if !RemotePermissions.canControl { RemotePermissions.requestControl() }
            if !groupControlIDs.contains(group.id) { groupControlIDs.append(group.id) }
        } else {
            groupControlIDs.removeAll { $0 == group.id }
        }
    }

    /// Członkowie w sieci, którym jeszcze nie powiedzieliśmy, że nadajemy (także ci, którzy pojawili się później).
    func announceStreams() {
        for groupID in streamingGroupIDs {
            guard let group = group(groupID) else { streamingGroupIDs.remove(groupID); continue }
            for member in members(of: group) where !member.isMe && member.online && !member.pending {
                let key = groupID + ":" + member.id
                guard !streamAnnounced.contains(key) else { continue }
                streamAnnounced.insert(key)
                tellStream(groupID, on: true, peerID: member.id)
            }
        }
        // Kto zniknął z sieci — przy powrocie dostanie wiadomość jeszcze raz.
        let online = Set(devices.filter(\.online).map(\.id))
        streamAnnounced = streamAnnounced.filter { key in
            guard let separator = key.firstIndex(of: ":") else { return false }
            return online.contains(String(key[key.index(after: separator)...]))
        }
    }

    private func tellStream(_ groupID: String, on: Bool, peerID: String) {
        guard let device = devices.first(where: { $0.id == peerID }), let (peer, host, port) = address(of: device) else { return }
        Task { [weak self] in
            do {
                try await self?.node.notifyGroupStream(groupID, on: on, to: peer, host: host, port: port)
            } catch {
                // Następny cykl spróbuje jeszcze raz.
                if on { self?.streamAnnounced.remove(groupID + ":" + peerID) }
            }
        }
    }

    func groupStreamChanged(_ groupID: String, peerID: String, on: Bool) {
        // Tylko potwierdzony członek tej grupy (PIN), nie każdy sparowany komputer.
        guard let group = group(groupID), store.peer(peerID)?.groupIDs.contains(groupID) == true else { return }
        if on {
            let isNew = liveStreams[groupID, default: []].insert(peerID).inserted
            if isNew, let device = devices.first(where: { $0.id == peerID }) {
                notify(title: String(localized: "\(device.name) nadaje ekran"),
                       body: String(localized: "Grupa „\(group.name)” — kliknij „Oglądaj” w Ferry (Grupy albo Sieć)."))
            }
        } else {
            liveStreams[groupID]?.remove(peerID)
        }
    }

    func watchStream(of device: DeviceItem) {
        openScreen(of: device, control: false)
    }
}
