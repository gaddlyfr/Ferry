import AppKit
import Observation
import ServiceManagement
import UserNotifications

/// Urządzenie na liście: sparowane i/lub widoczne w sieci.
struct DeviceItem: Identifiable, Equatable {
    var id: String
    var name: String
    var platform: String
    var paired: Bool
    var online: Bool
    var host: String?
    var port: UInt16?

    var symbol: String { platform == "windows" ? "desktopcomputer" : "laptopcomputer" }
}

/// Przesyłanie (pliki) do pokazania z postępem.
struct Transfer: Identifiable, Equatable {
    enum State: Equatable { case running, done, failed(String) }

    let id: UUID
    var peerName: String
    var incoming: Bool
    var files: Int = 0
    var totalBytes: Int64 = 0
    var doneBytes: Int64 = 0
    var state: State = .running
    var urls: [URL] = []
    var date = Date()

    var progress: Double { totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : (state == .running ? 0 : 1) }
}

/// Okienko parowania z kodem.
struct PairingPrompt: Identifiable, Equatable {
    let id: String
    let name: String
    let platform: String
    let code: String
    let incoming: Bool
    /// Użytkownik już zatwierdził — czekamy na drugi komputer.
    var waiting = false
}

@Observable
@MainActor
final class FerryModel {
    static let onlineWindow: TimeInterval = 15

    let identity: LocalIdentity
    let store: PeerStore
    let node: FerryNode
    let updates: UpdateChecker
    let downloads: URL
    private var discovery: Discovery?
    private let clipboard = ClipboardWatcher()
    private let defaults: UserDefaults

    private(set) var beacons: [String: Beacon] = [:]
    private(set) var paired: [PairedPeer] = []
    private(set) var transfers: [Transfer] = []
    private(set) var deviceErrors: [String: String] = [:]
    private(set) var busyDevices: Set<String> = []
    var pairingPrompt: PairingPrompt?
    var pairingError: String?
    private(set) var lastClipboard: (from: String, date: Date)?
    private(set) var startError: String?
    private var pairingContinuation: CheckedContinuation<Bool, Never>?
    private var tick: Timer?

    // MARK: Ustawienia

    var deviceName: String {
        didSet { defaults.set(deviceName, forKey: "deviceName") }
    }
    var clipboardSync: Bool {
        didSet {
            defaults.set(clipboardSync, forKey: "clipboardSync")
            clipboardSync ? clipboard.start() : clipboard.stop()
        }
    }
    var receiveFiles: Bool {
        didSet { defaults.set(receiveFiles, forKey: "receiveFiles") }
    }
    var revealReceived: Bool {
        didSet { defaults.set(revealReceived, forKey: "revealReceived") }
    }
    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            try? newValue ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
        }
    }

    static var isRunningTests: Bool { ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let id: String
        if let saved = defaults.string(forKey: "deviceID") {
            id = saved
        } else {
            id = UUID().uuidString.lowercased()
            defaults.set(id, forKey: "deviceID")
        }
        let name = defaults.string(forKey: "deviceName") ?? Host.current().localizedName ?? "Mac"
        deviceName = name
        clipboardSync = defaults.object(forKey: "clipboardSync") as? Bool ?? true
        receiveFiles = defaults.object(forKey: "receiveFiles") as? Bool ?? true
        revealReceived = defaults.object(forKey: "revealReceived") as? Bool ?? false
        identity = LocalIdentity(id: id, name: String(name.prefix(64)))
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Ferry")
        store = PeerStore(directory: support)
        downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].appending(path: "Ferry")
        node = FerryNode(identity: identity, store: store, downloads: downloads)
        updates = UpdateChecker(repository: "Ferry")
        paired = store.all
        node.delegate = self
        updates.canRestartNow = { [weak self] in
            guard let self else { return true }
            return self.pairingPrompt == nil && !self.transfers.contains { $0.state == .running }
        }
        clipboard.onText = { [weak self] text in self?.broadcastClipboard(text) }
        guard !Self.isRunningTests else { return }
        start()
    }

    private func start() {
        do {
            try node.start()
        } catch {
            startError = String(localized: "Nie udało się otworzyć portu \(FerryNode.defaultPort). Inny program go używa?")
            return
        }
        let discovery = Discovery(identity: identity, tcpPort: node.port) { [weak self] beacon in
            Task { @MainActor in self?.heard(beacon) }
        }
        discovery.start()
        self.discovery = discovery
        if clipboardSync { clipboard.start() }
        let tick = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.prune() }
        }
        RunLoop.main.add(tick, forMode: .common)
        self.tick = tick
        updates.startAutomaticChecks()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // MARK: Urządzenia

    var devices: [DeviceItem] {
        let now = Date()
        var items: [DeviceItem] = paired.map { peer in
            let beacon = beacons[peer.id]
            let online = beacon.map { now.timeIntervalSince($0.seen) < Self.onlineWindow } ?? false
            return DeviceItem(id: peer.id, name: beacon?.name ?? peer.name, platform: peer.platform, paired: true, online: online,
                              host: online ? beacon?.host : peer.lastHost, port: online ? beacon?.port : peer.lastPort)
        }
        for beacon in beacons.values where !items.contains(where: { $0.id == beacon.id }) {
            guard now.timeIntervalSince(beacon.seen) < Self.onlineWindow else { continue }
            items.append(DeviceItem(id: beacon.id, name: beacon.name, platform: beacon.platform, paired: false, online: true,
                                    host: beacon.host, port: beacon.port))
        }
        return items.sorted {
            if $0.paired != $1.paired { return $0.paired }
            if $0.online != $1.online { return $0.online }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    var onlinePaired: [DeviceItem] { devices.filter { $0.paired && $0.online } }

    private func heard(_ beacon: Beacon) {
        beacons[beacon.id] = beacon
        if store.peer(beacon.id) != nil {
            store.touch(id: beacon.id, name: beacon.name, host: beacon.host, port: beacon.port)
        }
    }

    private func prune() {
        let now = Date()
        beacons = beacons.filter { now.timeIntervalSince($0.value.seen) < 60 }
        paired = store.all
    }

    func refreshNow() {
        discovery?.announceNow()
        paired = store.all
    }

    var localAddresses: [String] { Discovery.localAddresses() }

    // MARK: Parowanie

    func pair(_ device: DeviceItem) {
        guard let host = device.host else { return }
        pair(host: host, port: device.port ?? FerryNode.defaultPort)
    }

    /// „192.168.1.20” albo „192.168.1.20:47800”.
    func pair(address: String) {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let parts = text.split(separator: ":")
        let port = parts.count == 2 ? UInt16(parts[1]) : nil
        pair(host: String(parts[0]), port: port ?? FerryNode.defaultPort)
    }

    private func pair(host: String, port: UInt16) {
        pairingError = nil
        Task {
            do {
                try await node.pair(host: host, port: port)
            } catch FerryError.declined {
                pairingError = nil
            } catch {
                pairingError = error.localizedDescription
            }
            paired = store.all
        }
    }

    /// Decyzja z okienka parowania.
    func answerPairing(_ accept: Bool) {
        if accept { pairingPrompt?.waiting = true } else { pairingPrompt = nil }
        pairingContinuation?.resume(returning: accept)
        pairingContinuation = nil
    }

    func forget(_ device: DeviceItem) {
        store.remove(device.id)
        paired = store.all
    }

    // MARK: Wysyłanie

    private func address(of device: DeviceItem) -> (PairedPeer, String, UInt16)? {
        guard let peer = store.peer(device.id), let host = device.host else { return nil }
        return (peer, host, device.port ?? FerryNode.defaultPort)
    }

    func sendFiles(_ urls: [URL], to device: DeviceItem) {
        guard !urls.isEmpty else { return }
        guard let (peer, host, port) = address(of: device) else {
            deviceErrors[device.id] = FerryError.unreachable.localizedDescription
            return
        }
        deviceErrors[device.id] = nil
        Task {
            do {
                try await node.sendFiles(urls, to: peer, host: host, port: port)
            } catch {
                deviceErrors[device.id] = error.localizedDescription
            }
        }
    }

    func sendClipboard(to device: DeviceItem) {
        guard let text = clipboard.currentText, !text.isEmpty else {
            deviceErrors[device.id] = String(localized: "Schowek nie zawiera tekstu.")
            return
        }
        send(text, to: device, manual: true)
    }

    private func broadcastClipboard(_ text: String) {
        guard clipboardSync else { return }
        for device in onlinePaired { send(text, to: device, manual: false) }
    }

    private func send(_ text: String, to device: DeviceItem, manual: Bool) {
        guard let (peer, host, port) = address(of: device) else { return }
        busyDevices.insert(device.id)
        Task {
            defer { busyDevices.remove(device.id) }
            do {
                try await node.sendClipboard(text, to: peer, host: host, port: port)
                deviceErrors[device.id] = nil
            } catch FerryError.remote(code: "disabled", _) where !manual {
                // Druga strona ma wyłączony wspólny schowek — przy automatycznym wysyłaniu to nie błąd.
            } catch {
                deviceErrors[device.id] = error.localizedDescription
            }
        }
    }

    func openDownloads() {
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        NSWorkspace.shared.open(downloads)
    }

    func reveal(_ transfer: Transfer) {
        let existing = transfer.urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        if existing.isEmpty { openDownloads() } else { NSWorkspace.shared.activateFileViewerSelecting(existing) }
    }

    func clearFinishedTransfers() {
        transfers.removeAll { $0.state != .running }
    }

    private func notify(title: String, body: String, reveal: [URL] = []) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.userInfo = ["reveal": reveal.map(\.path)]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

extension FerryModel: FerryNodeDelegate {
    func node(_ node: FerryNode, confirmPairingWith peer: Hello, code: String, incoming: Bool) async -> Bool {
        pairingContinuation?.resume(returning: false)
        pairingPrompt = PairingPrompt(id: peer.id, name: peer.name, platform: peer.platform, code: code, incoming: incoming)
        PairingWindow.show(model: self)
        if incoming {
            notify(title: String(localized: "Parowanie: \(peer.name)"),
                   body: String(localized: "Kod: \(FerryCrypto.formatCode(code)). Sprawdź, czy na drugim komputerze widać ten sam."))
        }
        return await withCheckedContinuation { pairingContinuation = $0 }
    }

    func node(_ node: FerryNode, pairingEndedWith peerID: String) {
        guard pairingPrompt?.id == peerID else { return }
        pairingContinuation?.resume(returning: false)
        pairingContinuation = nil
        pairingPrompt = nil
        PairingWindow.close()
    }

    func node(_ node: FerryNode, didPair peer: PairedPeer) {
        paired = store.all
        pairingError = nil
    }

    func node(_ node: FerryNode, receivedClipboard text: String, from peer: PairedPeer) -> Bool {
        guard clipboardSync else { return false }
        clipboard.write(text)
        lastClipboard = (peer.name, Date())
        return true
    }

    func nodeAcceptsFiles(_ node: FerryNode) -> Bool { receiveFiles }

    func node(_ node: FerryNode, transfer update: TransferUpdate) {
        var transfer = transfers.first { $0.id == update.id }
            ?? Transfer(id: update.id, peerName: update.peerName, incoming: update.direction == .incoming)
        switch update.phase {
        case let .started(files, bytes):
            transfer.files = files
            transfer.totalBytes = bytes
        case let .progress(bytes):
            transfer.doneBytes = bytes
        case let .finished(urls):
            transfer.state = .done
            transfer.urls = urls
            transfer.doneBytes = transfer.totalBytes
            if transfer.incoming {
                notify(title: String(localized: "Odebrano z: \(transfer.peerName)"),
                       body: urls.map(\.lastPathComponent).joined(separator: ", "), reveal: urls)
                if revealReceived { NSWorkspace.shared.activateFileViewerSelecting(urls) }
            }
        case let .failed(message):
            transfer.state = .failed(message)
        }
        if let index = transfers.firstIndex(where: { $0.id == transfer.id }) {
            transfers[index] = transfer
        } else {
            transfers.insert(transfer, at: 0)
            if transfers.count > 8 { transfers.removeLast(transfers.count - 8) }
        }
    }
}
