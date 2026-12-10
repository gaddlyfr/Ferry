import Foundation

// MARK: - Podgląd ekranu, sterowanie i wspólna mysz (PROTOCOL 6.4, 6.5)

extension FerryNode {
    static let maxFramesPerSecond = 15.0

    /// Strona udostępniająca ekran / sterowana. Zwraca true, jeśli to była sesja ekranu (rozmowa skończona).
    func serveScreen(_ type: String, json: [String: Any], session: Session, peer: PairedPeer) async throws -> Bool {
        switch type {
        case "screen-start":
            try await serveScreenSession(json: json, session: session, peer: peer)
            return true
        case "kvm-start":
            try await serveSharedSession(json: json, session: session, peer: peer)
            return true
        default:
            return false
        }
    }

    private func serveScreenSession(json: [String: Any], session: Session, peer: PairedPeer) async throws {
        let channel = session.channel
        let access = await MainActor.run { delegate?.node(self, remoteAccessFor: peer) }
        guard session.has(Caps.screen), let access, access.view, let source = access.source else {
            try await channel.send(["t": "error", "code": "disabled"])
            return
        }
        let maxWidth = min(max(json["maxWidth"] as? Int ?? 1600, 320), 3840)
        let control = (json["control"] as? Bool ?? false) && access.control && access.sink != nil
        let first = try await source.capture(maxWidth: maxWidth)
        try await channel.send(["t": "ok", "control": control, "w": first.width, "h": first.height])
        await MainActor.run { delegate?.node(self, remoteSession: peer, kind: .screen, active: true) }
        defer { Task { @MainActor in self.delegate?.node(self, remoteSession: peer, kind: .screen, active: false) } }

        let (acks, ackContinuation) = AsyncStream<Void>.makeStream()
        let sender = Task {
            var frame: ScreenFrame? = first
            var iterator = acks.makeAsyncIterator()
            while !Task.isCancelled {
                let started = Date()
                let current: ScreenFrame
                if let pending = frame {
                    current = pending
                    frame = nil
                } else {
                    current = try await source.capture(maxWidth: maxWidth)
                }
                try await channel.send(["t": "frame", "w": current.width, "h": current.height])
                try await channel.send(chunk: current.jpeg)
                guard await iterator.next() != nil else { return }
                let wait = 1 / Self.maxFramesPerSecond - Date().timeIntervalSince(started)
                if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            }
        }
        defer {
            sender.cancel()
            ackContinuation.finish()
        }
        while true {
            channel.channel.setTimeout(30)
            guard case let .message(message) = try await channel.receive() else { continue }
            switch message["t"] as? String {
            case "ack":
                ackContinuation.yield()
            case "input":
                if control, let event = InputEvent(json: message) { access.sink?.apply(event, from: peer) }
            case "bye":
                return
            default:
                throw FerryError.protocolViolation("ekran")
            }
        }
    }

    private func serveSharedSession(json: [String: Any], session: Session, peer: PairedPeer) async throws {
        let channel = session.channel
        let access = await MainActor.run { delegate?.node(self, remoteAccessFor: peer) }
        guard session.has(Caps.kvm), let access, access.control, let sink = access.sink,
              let edge = (json["edge"] as? String).flatMap(ScreenEdge.init(rawValue:)) else {
            try await channel.send(["t": "error", "code": "disabled"])
            return
        }
        try await channel.send(["t": "ok"])
        await MainActor.run { delegate?.node(self, remoteSession: peer, kind: .shared, active: true) }
        sink.beginShared(edge: edge, position: (json["pos"] as? NSNumber)?.doubleValue ?? 0.5, from: peer) { position in
            Task { try? await channel.send(["t": "kvm-leave", "pos": position]) }
        }
        defer {
            sink.endShared()
            Task { @MainActor in self.delegate?.node(self, remoteSession: peer, kind: .shared, active: false) }
        }
        while true {
            channel.channel.setTimeout(120)
            guard case let .message(message) = try await channel.receive() else { continue }
            switch message["t"] as? String {
            case "input":
                if let event = InputEvent(json: message) { sink.apply(event, from: peer) }
            case "bye":
                return
            default:
                throw FerryError.protocolViolation("kvm")
            }
        }
    }

    /// Podgląd ekranu drugiego komputera (opcjonalnie ze sterowaniem).
    func openScreen(of peer: PairedPeer, host: String, port: UInt16, maxWidth: Int = 1600, control: Bool) async throws -> RemoteScreen {
        let session = try await openSession(to: peer, host: host, port: port)
        guard session.has(Caps.screen) else {
            session.channel.close()
            throw FerryError.remote(code: "unsupported", message: nil)
        }
        session.channel.channel.setTimeout(15)
        try await session.channel.send(["t": "screen-start", "maxWidth": maxWidth, "control": control])
        let reply: [String: Any]
        do {
            reply = try await session.channel.expect("ok")
        } catch {
            session.channel.close()
            throw error
        }
        return RemoteScreen(channel: session.channel, control: reply["control"] as? Bool ?? false,
                            width: reply["w"] as? Int ?? 0, height: reply["h"] as? Int ?? 0)
    }

    /// Wspólna mysz: kursor wjeżdża na ekran drugiego komputera.
    func openShared(with peer: PairedPeer, host: String, port: UInt16, edge: ScreenEdge, position: Double) async throws -> SharedInput {
        let session = try await openSession(to: peer, host: host, port: port)
        guard session.has(Caps.kvm) else {
            session.channel.close()
            throw FerryError.remote(code: "unsupported", message: nil)
        }
        session.channel.channel.setTimeout(10)
        try await session.channel.send(["t": "kvm-start", "edge": edge.rawValue, "pos": position])
        do {
            _ = try await session.channel.expect("ok")
        } catch {
            session.channel.close()
            throw error
        }
        return SharedInput(channel: session.channel)
    }
}

/// Otwarta sesja podglądu ekranu po stronie oglądającego.
final class RemoteScreen: @unchecked Sendable {
    let channel: SecureChannel
    let control: Bool
    let width: Int
    let height: Int

    init(channel: SecureChannel, control: Bool, width: Int, height: Int) {
        self.channel = channel
        self.control = control
        self.width = width
        self.height = height
    }

    /// Odbiera klatki aż do zamknięcia; po każdej potwierdza (`ack`), więc szybkość dopasowuje się do sieci.
    func receiveFrames(_ onFrame: @escaping @Sendable (ScreenFrame) async -> Void) async throws {
        while true {
            channel.channel.setTimeout(30)
            let header = try await channel.expect("frame")
            guard case let .chunk(jpeg) = try await channel.receive() else { throw FerryError.protocolViolation("klatka") }
            await onFrame(ScreenFrame(jpeg: jpeg, width: header["w"] as? Int ?? 0, height: header["h"] as? Int ?? 0))
            try await channel.send(["t": "ack"])
        }
    }

    func send(_ event: InputEvent) async {
        guard control else { return }
        try? await channel.send(event.json)
    }

    func close() {
        Task {
            try? await channel.send(["t": "bye"])
            channel.close()
        }
    }
}

/// Otwarta sesja wspólnej myszy po stronie sterującej.
final class SharedInput: @unchecked Sendable {
    let channel: SecureChannel

    init(channel: SecureChannel) {
        self.channel = channel
    }

    func send(_ event: InputEvent) async throws {
        try await channel.send(event.json)
    }

    /// Czeka, aż kursor wyjedzie z drugiego ekranu; zwraca pozycję 0…1 wzdłuż krawędzi (nil = połączenie zerwane).
    func waitForLeave() async -> Double? {
        while true {
            channel.channel.setTimeout(3600)
            guard let incoming = try? await channel.receive() else { return nil }
            if case let .message(json) = incoming, json["t"] as? String == "kvm-leave" {
                return (json["pos"] as? NSNumber)?.doubleValue ?? 0.5
            }
        }
    }

    func close() {
        Task {
            try? await channel.send(["t": "bye"])
            channel.close()
        }
    }
}
