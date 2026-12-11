import Foundation

/// Członek grupy do pokazania.
struct GroupMember: Identifiable, Equatable {
    var id: String
    var name: String
    var platform: String
    var isMe = false
    var online = false
    /// Widać go w sieci w tej grupie, ale jeszcze nie jest sparowany z tym Makiem (łączenie trwa).
    var pending = false

    var symbol: String { platform == "windows" ? "desktopcomputer" : "laptopcomputer" }
}

/// Grupa ogłaszana przez komputery w sieci, do której ten Mac nie należy.
struct NearbyGroup: Identifiable, Equatable {
    var id: String
    var name: String
    /// Komputery w sieci, przez które można dołączyć.
    var hosts: [String]
}

// MARK: - Grupy połączeń (PROTOCOL 9)

extension FerryModel {
    /// Ile razy z rzędu próbujemy sparować się automatycznie z członkiem grupy, zanim przestaniemy (do restartu Ferry).
    static let groupAttemptLimit = 3
    static let groupRetry: TimeInterval = 60

    func refreshGroups() {
        groups = groupStore.all
    }

    func group(_ id: String) -> FerryGroup? { groups.first { $0.id == id } }

    /// Ten Mac, sparowani członkowie (z grupą) i komputery w sieci ogłaszające grupę, z którymi łączenie jeszcze trwa.
    func members(of group: FerryGroup) -> [GroupMember] {
        let now = Date()
        var result = [GroupMember(id: identity.id, name: deviceName, platform: "mac", isMe: true, online: true)]
        let deviceList = devices
        for peer in paired where peer.groupIDs.contains(group.id) {
            let device = deviceList.first { $0.id == peer.id }
            result.append(GroupMember(id: peer.id, name: device?.name ?? peer.name, platform: peer.platform, online: device?.online ?? false))
        }
        for beacon in beacons.values where now.timeIntervalSince(beacon.seen) < Self.onlineWindow
            && beacon.groups.contains(where: { $0.id == group.id }) && !result.contains(where: { $0.id == beacon.id }) {
            result.append(GroupMember(id: beacon.id, name: beacon.name, platform: beacon.platform, online: true, pending: true))
        }
        return result
    }

    /// Grupy ogłaszane w sieci, do których ten Mac nie należy.
    var nearbyGroups: [NearbyGroup] {
        let now = Date()
        var found: [String: NearbyGroup] = [:]
        for beacon in beacons.values.sorted(by: { $0.id < $1.id }) where now.timeIntervalSince(beacon.seen) < Self.onlineWindow {
            for advertised in beacon.groups where group(advertised.id) == nil {
                found[advertised.id, default: NearbyGroup(id: advertised.id, name: advertised.name, hosts: [])].hosts.append(beacon.id)
            }
        }
        return found.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Nowa grupa z tym Makiem jako pierwszym członkiem. Zwraca opis błędu albo nil.
    @discardableResult
    func createGroup(name: String, pin: String) -> String? {
        let clean = FerryGroup.cleanName(name)
        guard !clean.isEmpty else { return String(localized: "Podaj nazwę grupy.") }
        guard let pin = GroupCrypto.normalizePIN(pin) else { return String(localized: "PIN to od 4 do 8 cyfr.") }
        groupStore.save(FerryGroup(id: UUID().uuidString.lowercased(), name: clean, pin: pin))
        refreshGroups()
        announce()
        return nil
    }

    /// Dołącza do grupy z sieci PIN-em: próbuje kolejnych członków (zły PIN kończy od razu). Zwraca opis błędu albo nil.
    func joinGroup(_ nearby: NearbyGroup, pin text: String) async -> String? {
        guard let pin = GroupCrypto.normalizePIN(text) else { return String(localized: "PIN to od 4 do 8 cyfr.") }
        joiningGroup = nearby.id
        defer { joiningGroup = nil }
        var lastError: Error = FerryError.unreachable
        for hostID in nearby.hosts {
            guard let beacon = beacons[hostID] else { continue }
            do {
                let join = try await node.joinGroup(nearby.id, pin: pin, host: beacon.host, port: beacon.port)
                let name = join.groupName.isEmpty ? nearby.name : join.groupName
                groupStore.save(FerryGroup(id: nearby.id, name: name, pin: pin))
                refreshGroups()
                refreshPaired()
                announce()
                // Pozostali członkowie: sparowanie od razu (nie czekamy na następne rozgłoszenie).
                reconcileGroups()
                return nil
            } catch FerryError.remote(code: "pin", _) {
                return String(localized: "Zły PIN.")
            } catch {
                lastError = error
            }
        }
        return lastError.localizedDescription
    }

    /// Wychodzi z grupy: członkowie dostają `group-leave`, a komputery sparowane tylko przez tę grupę są zapominane.
    func leaveGroup(_ group: FerryGroup) {
        let peers = store.all.filter { $0.groupIDs.contains(group.id) }
        let deviceList = devices
        for peer in peers {
            guard let device = deviceList.first(where: { $0.id == peer.id }), device.online, let host = device.host else { continue }
            let port = device.port ?? FerryNode.defaultPort
            Task { try? await node.notifyGroupLeave(group.id, to: peer, host: host, port: port) }
        }
        setGroupSync(false, for: group)
        groupStore.remove(group.id)
        // Chwilę później (wiadomości wyszły), żeby `group-leave` szło jeszcze ze starym kluczem.
        Task {
            try? await Task.sleep(for: .seconds(2))
            for peer in peers { dropGroup(group.id, from: peer.id) }
        }
        refreshGroups()
        announce()
    }

    /// Usuwa grupę u komputera; sparowany tylko przez grupy i bez żadnej wspólnej grupy — zapominany.
    private func dropGroup(_ groupID: String, from peerID: String) {
        store.setGroup(groupID, member: false, for: peerID)
        if let peer = store.peer(peerID), peer.viaGroup == true, peer.groupIDs.isEmpty,
           let device = devices.first(where: { $0.id == peerID }) {
            forget(device)
        }
        refreshPaired()
    }

    func unlockGroup(_ group: FerryGroup) {
        groupStore.unlock(group.id)
        groupAttempts = [:]
        refreshGroups()
    }

    /// Wysyła pliki do wszystkich członków grupy w sieci.
    func sendFiles(_ urls: [URL], toGroup group: FerryGroup) {
        for member in members(of: group) where !member.isMe && !member.pending {
            guard let device = devices.first(where: { $0.id == member.id }), device.paired else { continue }
            sendFiles(urls, to: device, group: group.id)
        }
    }

    /// Członkowie moich grup widziani w sieci: sparowani dostają znacznik grupy, niesparowani — automatyczne dołączenie
    /// (zaczyna komputer o mniejszym id; raz na minutę, najwyżej `groupAttemptLimit` nieudanych prób).
    func reconcileGroups(with only: Beacon? = nil) {
        let now = Date()
        let mine = Dictionary(groups.filter { !$0.locked }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard !mine.isEmpty else { return }
        let heard = only.map { [$0] } ?? beacons.values.filter { now.timeIntervalSince($0.seen) < Self.onlineWindow }
        var changed = false
        for beacon in heard {
            let shared = beacon.groups.compactMap { mine[$0.id] }
            guard let first = shared.first else { continue }
            if let peer = store.peer(beacon.id) {
                for group in shared where !peer.groupIDs.contains(group.id) {
                    store.setGroup(group.id, member: true, for: peer.id)
                    changed = true
                }
                continue
            }
            guard Self.shouldAutoJoin(me: identity.id, them: beacon.id, attempt: groupAttempts[beacon.id], now: now) else { continue }
            let failures = groupAttempts[beacon.id]?.failures ?? 0
            groupAttempts[beacon.id] = (now, failures)
            let id = beacon.id
            Task {
                do {
                    _ = try await node.joinGroup(first.id, pin: first.pin, host: beacon.host, port: beacon.port)
                    groupAttempts[id] = nil
                } catch {
                    groupAttempts[id] = (Date(), failures + 1)
                }
                refreshPaired()
                refreshGroups()
            }
        }
        if changed { refreshPaired() }
    }

    /// Czy ten Mac ma zacząć dołączanie do członka grupy: tylko mniejsze id (bez dwóch rozmów naraz), raz na
    /// `groupRetry`, po `groupAttemptLimit` nieudanych — wcale (np. ktoś podszywa się pod grupę).
    nonisolated static func shouldAutoJoin(me: String, them: String, attempt: (at: Date, failures: Int)?, now: Date) -> Bool {
        guard me < them else { return false }
        guard let attempt else { return true }
        return attempt.failures < groupAttemptLimit && now.timeIntervalSince(attempt.at) >= groupRetry
    }

    func groupJoined(_ groupID: String, peer: PairedPeer, incoming: Bool) {
        refreshPaired()
        refreshGroups()
        guard incoming, let group = group(groupID) else { return }
        notify(title: String(localized: "Grupa „\(group.name)”"), body: String(localized: "Dołączył: \(peer.name)"))
    }

    func groupFailed(_ groupID: String, locked: Bool) {
        refreshGroups()
        guard let group = group(groupID) else { return }
        if locked {
            notify(title: String(localized: "Grupa „\(group.name)” zablokowana"),
                   body: String(localized: "Za dużo błędnych PIN-ów. Nikt nie dołączy, dopóki nie klikniesz „Odblokuj” (Ferry → Grupy)."))
        } else {
            notify(title: String(localized: "Grupa „\(group.name)”"), body: String(localized: "Ktoś podał zły PIN."))
        }
    }

    func peerLeftGroup(_ peerID: String, group groupID: String) {
        dropGroup(groupID, from: peerID)
    }
}
