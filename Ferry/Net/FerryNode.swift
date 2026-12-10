import CryptoKit
import Foundation
import Network

/// Zmiana stanu przesyłania (do paska postępu i historii).
struct TransferUpdate: Sendable {
    enum Direction: Sendable { case incoming, outgoing }
    enum Phase: Sendable {
        case started(files: Int, bytes: Int64)
        case progress(bytes: Int64)
        case finished([URL])
        case failed(String)
    }

    let id: UUID
    let peerName: String
    let direction: Direction
    let phase: Phase
}

/// Zdarzenia sieci dla interfejsu. Wywoływane na wątku głównym.
@MainActor
protocol FerryNodeDelegate: AnyObject {
    /// Prośba o parowanie (przychodząca albo wychodząca) — zwraca decyzję użytkownika.
    func node(_ node: FerryNode, confirmPairingWith peer: Hello, code: String, incoming: Bool) async -> Bool
    /// Parowanie zakończone (udane, odrzucone albo przerwane) — schowaj okienko z kodem.
    func node(_ node: FerryNode, pairingEndedWith peerID: String)
    func node(_ node: FerryNode, didPair peer: PairedPeer)
    /// Zwraca false, gdy „Wspólny schowek” jest wyłączony.
    func node(_ node: FerryNode, receivedClipboard text: String, from peer: PairedPeer) -> Bool
    func nodeAcceptsFiles(_ node: FerryNode) -> Bool
    func node(_ node: FerryNode, transfer: TransferUpdate)
}

/// Serwer i klient protokołu Ferry (docs/PROTOCOL.md).
final class FerryNode: @unchecked Sendable {
    static let defaultPort: UInt16 = 47800
    static let chunkSize = 256 * 1024
    static let maxClipboardBytes = 1_048_576

    let identity: LocalIdentity
    let store: PeerStore
    let downloads: URL
    @MainActor weak var delegate: FerryNodeDelegate?

    private(set) var port: UInt16 = 0
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "ferry.node")
    private let lock = NSLock()
    private var pairingInProgress = false

    init(identity: LocalIdentity, store: PeerStore, downloads: URL) {
        self.identity = identity
        self.store = store
        self.downloads = downloads
    }

    // MARK: Serwer

    /// Nasłuchuje na pierwszym wolnym porcie z zakresu (domyślnie 47800–47809).
    func start(preferredPort: UInt16 = FerryNode.defaultPort, attempts: UInt16 = 10) throws {
        var lastError: Error = FerryError.unreachable
        for candidate in preferredPort..<(preferredPort + attempts) {
            do {
                let parameters = NWParameters.tcp
                parameters.allowLocalEndpointReuse = true
                let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: candidate)!)
                let ready = try waitUntilReady(listener)
                guard ready else { listener.cancel(); continue }
                self.listener = listener
                port = candidate
                return
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func waitUntilReady(_ listener: NWListener) throws -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        var result = false
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: result = true; semaphore.signal()
            case .failed, .cancelled: semaphore.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            let channel = FrameChannel(connection: connection)
            Task { await self.handleIncoming(channel) }
        }
        listener.start(queue: queue)
        _ = semaphore.wait(timeout: .now() + 3)
        listener.stateUpdateHandler = nil
        return result
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func beginPairing() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !pairingInProgress else { return false }
        pairingInProgress = true
        return true
    }

    private func endPairing() {
        lock.lock()
        pairingInProgress = false
        lock.unlock()
    }

    private func handleIncoming(_ channel: FrameChannel) async {
        do {
            try await channel.start()
            channel.setTimeout(10)
            var reservedPairing = false
            let session = try await Handshake.server(channel, identity: identity, keyFor: { store.key(for: $0) }, canPair: {
                reservedPairing = beginPairing()
                return reservedPairing
            })
            if session.mode == .pair {
                defer { endPairing() }
                _ = try await runPairing(session, host: channel.remoteHost, port: nil, incoming: true)
            } else {
                store.touch(id: session.peer.id, name: session.peer.name, host: channel.remoteHost, port: nil)
                try await serve(session)
            }
        } catch {
            // Pojedyncze nieudane połączenie nie wymaga komunikatu (np. skaner portów, zerwana sieć).
        }
        channel.close()
    }

    /// Obsługa sparowanego połączenia: schowek i pliki (PROTOCOL 4).
    private func serve(_ session: Session) async throws {
        guard let peer = store.peer(session.peer.id) else { throw FerryError.notPaired }
        let channel = session.channel
        var receiver: FileReceiver?
        defer { receiver?.abort() }
        while true {
            channel.channel.setTimeout(30)
            let incoming = try await channel.receive()
            switch incoming {
            case let .chunk(data):
                guard let receiver else { throw FerryError.protocolViolation("dane bez pliku") }
                try receiver.append(data)
            case let .message(json):
                switch json["t"] as? String {
                case "clip":
                    guard let text = json["text"] as? String else { throw FerryError.protocolViolation("clip") }
                    guard text.utf8.count <= Self.maxClipboardBytes else {
                        try await channel.send(["t": "error", "code": "too-big"])
                        continue
                    }
                    let accepted = await MainActor.run { delegate?.node(self, receivedClipboard: text, from: peer) ?? false }
                    try await channel.send(accepted ? ["t": "ok"] : ["t": "error", "code": "disabled"])
                case "files":
                    let accepts = await MainActor.run { delegate?.nodeAcceptsFiles(self) ?? false }
                    guard accepts else {
                        try await channel.send(["t": "error", "code": "disabled"])
                        continue
                    }
                    let count = json["count"] as? Int ?? 0
                    let bytes = (json["bytes"] as? NSNumber)?.int64Value ?? 0
                    receiver = FileReceiver(directory: downloads, transferID: UUID(), peerName: peer.name)
                    try await channel.send(["t": "ok"])
                    await report(receiver!.transferID, peer.name, .incoming, .started(files: count, bytes: bytes))
                case "file":
                    guard let receiver, let name = json["name"] as? String,
                          let size = (json["size"] as? NSNumber)?.int64Value, size >= 0 else {
                        throw FerryError.protocolViolation("file")
                    }
                    try receiver.begin(name: name, size: size)
                case "file-end":
                    guard let receiver, let hash = json["sha256"] as? String else { throw FerryError.protocolViolation("file-end") }
                    do {
                        try receiver.finish(sha256: hash)
                        try await channel.send(["t": "ok"])
                        await report(receiver.transferID, peer.name, .incoming, .progress(bytes: receiver.totalBytes))
                    } catch let FileReceiver.Failure.code(code) {
                        try await channel.send(["t": "error", "code": code])
                        await report(receiver.transferID, peer.name, .incoming, .failed(FerryError.describe(code)))
                    }
                case "bye":
                    if let receiver, !receiver.saved.isEmpty {
                        await report(receiver.transferID, peer.name, .incoming, .finished(receiver.saved))
                    }
                    receiver = nil
                    return
                default:
                    throw FerryError.protocolViolation("nieznana wiadomość")
                }
            }
        }
    }

    // MARK: Parowanie

    /// Wspólne dla obu stron: kod, decyzja użytkownika, wymiana `pair-ok` / `pair-no` (PROTOCOL 3.4).
    private func runPairing(_ session: Session, host: String?, port: UInt16?, incoming: Bool) async throws -> PairedPeer? {
        guard let code = session.code, let pairKey = session.pairKey else { throw FerryError.protocolViolation("brak kodu") }
        let channel = session.channel
        channel.channel.setTimeout(120)
        let peerID = session.peer.id

        // Decyzja drugiej strony może przyjść, zanim użytkownik kliknie — „nie” od razu chowa okienko.
        let remoteDecision = Task { () -> Bool in
            let incoming = try await channel.receive()
            guard case let .message(json) = incoming else { throw FerryError.protocolViolation("pair") }
            let ok = json["t"] as? String == "pair-ok"
            if !ok { await MainActor.run { self.delegate?.node(self, pairingEndedWith: peerID) } }
            return ok
        }
        let accepted: Bool = await {
            guard let delegate = await MainActor.run(body: { self.delegate }) else { return false }
            return await delegate.node(self, confirmPairingWith: session.peer, code: code, incoming: incoming)
        }()
        try? await channel.send(["t": accepted ? "pair-ok" : "pair-no"])
        guard accepted else {
            await MainActor.run { delegate?.node(self, pairingEndedWith: peerID) }
            channel.close()
            throw FerryError.declined
        }
        let theirs: Bool
        do {
            theirs = try await remoteDecision.value
        } catch {
            await MainActor.run { delegate?.node(self, pairingEndedWith: peerID) }
            throw error
        }
        await MainActor.run { delegate?.node(self, pairingEndedWith: peerID) }
        guard theirs else { throw FerryError.declined }
        let peer = PairedPeer(id: peerID, name: session.peer.name, platform: session.peer.platform, key: pairKey,
                              lastHost: host, lastPort: port)
        store.save(peer)
        await MainActor.run { delegate?.node(self, didPair: peer) }
        channel.close()
        return peer
    }

    /// Paruje z urządzeniem pod adresem (z wykrywania albo wpisanym ręcznie).
    @discardableResult
    func pair(host: String, port: UInt16) async throws -> PairedPeer {
        guard beginPairing() else { throw FerryError.remote(code: "busy", message: nil) }
        defer { endPairing() }
        let channel = try await FrameChannel.connect(host: host, port: port)
        defer { channel.close() }
        channel.setTimeout(10)
        let session = try await Handshake.client(channel, identity: identity, pairedKey: nil)
        guard let peer = try await runPairing(session, host: host, port: port, incoming: false) else { throw FerryError.declined }
        return peer
    }

    // MARK: Klient (sparowany)

    private func openSession(to peer: PairedPeer, host: String, port: UInt16) async throws -> Session {
        let channel = try await FrameChannel.connect(host: host, port: port)
        channel.setTimeout(10)
        do {
            let session = try await Handshake.client(channel, identity: identity, pairedKey: peer.key)
            guard session.peer.id == peer.id else { throw FerryError.unknownDevice }
            store.touch(id: peer.id, name: session.peer.name, host: host, port: port)
            return session
        } catch FerryError.remote(code: "unknown-device", _) {
            channel.close()
            throw FerryError.unknownDevice
        } catch {
            channel.close()
            throw error
        }
    }

    func sendClipboard(_ text: String, to peer: PairedPeer, host: String, port: UInt16) async throws {
        guard text.utf8.count <= Self.maxClipboardBytes else { throw FerryError.remote(code: "too-big", message: nil) }
        let session = try await openSession(to: peer, host: host, port: port)
        defer { session.channel.close() }
        session.channel.channel.setTimeout(30)
        try await session.channel.send(["t": "clip", "text": text])
        _ = try await session.channel.expect("ok")
        try? await session.channel.send(["t": "bye"])
    }

    /// Wysyła pliki i foldery (rekurencyjnie, ze ścieżkami względnymi).
    func sendFiles(_ urls: [URL], to peer: PairedPeer, host: String, port: UInt16, transferID: UUID = UUID()) async throws {
        let items = FileSender.collect(urls)
        guard !items.isEmpty else { return }
        let total = items.reduce(Int64(0)) { $0 + $1.size }
        await report(transferID, peer.name, .outgoing, .started(files: items.count, bytes: total))
        do {
            let session = try await openSession(to: peer, host: host, port: port)
            defer { session.channel.close() }
            let channel = session.channel
            channel.channel.setTimeout(30)
            try await channel.send(["t": "files", "count": items.count, "bytes": total])
            _ = try await channel.expect("ok")
            var sent: Int64 = 0
            var lastReport = Date.distantPast
            for item in items {
                try await channel.send(["t": "file", "name": item.relativePath, "size": item.size])
                let handle = try FileHandle(forReadingFrom: item.url)
                defer { try? handle.close() }
                var hasher = SHA256()
                var remaining = item.size
                while remaining > 0 {
                    let data = try handle.read(upToCount: Int(min(Int64(Self.chunkSize), remaining))) ?? Data()
                    guard !data.isEmpty else { throw FerryError.protocolViolation("plik się zmienił w trakcie wysyłania") }
                    hasher.update(data: data)
                    channel.channel.setTimeout(30)
                    try await channel.send(chunk: data)
                    remaining -= Int64(data.count)
                    sent += Int64(data.count)
                    if Date().timeIntervalSince(lastReport) > 0.15 {
                        lastReport = Date()
                        await report(transferID, peer.name, .outgoing, .progress(bytes: sent))
                    }
                }
                let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                try await channel.send(["t": "file-end", "sha256": digest])
                channel.channel.setTimeout(60)
                _ = try await channel.expect("ok")
            }
            try? await channel.send(["t": "bye"])
            await report(transferID, peer.name, .outgoing, .progress(bytes: sent))
            await report(transferID, peer.name, .outgoing, .finished(items.map(\.url)))
        } catch {
            await report(transferID, peer.name, .outgoing, .failed(error.localizedDescription))
            throw error
        }
    }

    private func report(_ id: UUID, _ name: String, _ direction: TransferUpdate.Direction, _ phase: TransferUpdate.Phase) async {
        let update = TransferUpdate(id: id, peerName: name, direction: direction, phase: phase)
        await MainActor.run { delegate?.node(self, transfer: update) }
    }
}
