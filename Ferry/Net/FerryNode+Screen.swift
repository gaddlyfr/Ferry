import Foundation

// MARK: - Podgląd ekranu, sterowanie i wspólna mysz (PROTOCOL 6.4, 6.5)

extension FerryNode {
    /// Klatki wysłane bez potwierdzenia (PROTOCOL 6.4).
    static let framesInFlight = 4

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
        let settings = SettingsBox(ScreenSettings(json: json, base: .legacy))
        let control = (json["control"] as? Bool ?? false) && access.control && access.sink != nil
        let start = settings.value
        let first = try await source.capture(start)
        try await channel.send(["t": "ok", "control": control, "w": first.width, "h": first.height])
        await MainActor.run { delegate?.node(self, remoteSession: peer, kind: .screen, active: true) }
        defer {
            source.stop()
            Task { @MainActor in self.delegate?.node(self, remoteSession: peer, kind: .screen, active: false) }
        }

        let (acks, ackContinuation) = AsyncStream<Void>.makeStream()
        let slot = FrameSlot()
        await slot.put(first)
        // Przechwytywanie + kodowanie: osobne zadanie, w tempie `fps`; nieruchomy obraz nie trafia do bufora.
        let producer = Task {
            while !Task.isCancelled {
                let started = Date()
                let current = settings.value
                let frame = try await source.capture(current)
                if !frame.isRepeat { await slot.put(frame) }
                let wait = 1 / Double(current.fps) - Date().timeIntervalSince(started)
                if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            }
        }
        // Wysyłka: najnowsza klatka, gdy w drodze jest mniej niż `framesInFlight`.
        let sender = Task {
            var iterator = acks.makeAsyncIterator()
            var inFlight = 0
            var lastSequence = 0
            while !Task.isCancelled {
                while inFlight >= Self.framesInFlight {
                    guard await iterator.next() != nil else { return }
                    inFlight -= 1
                }
                guard let (frame, sequence) = await slot.next(after: lastSequence, heartbeat: 5) else { continue }
                if sequence == lastSequence, Task.isCancelled { return }
                lastSequence = sequence
                try await channel.send(["t": "frame", "w": frame.width, "h": frame.height])
                try await channel.send(chunk: frame.jpeg)
                inFlight += 1
            }
        }
        defer {
            producer.cancel()
            sender.cancel()
            ackContinuation.finish()
            Task { await slot.finish() }
        }
        while true {
            channel.channel.setTimeout(30)
            guard case let .message(message) = try await channel.receive() else { continue }
            switch message["t"] as? String {
            case "ack":
                ackContinuation.yield()
            case "input":
                if control, let event = InputEvent(json: message) { access.sink?.apply(event, from: peer) }
            case "screen-config":
                settings.value = ScreenSettings(json: message, base: settings.value)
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
    func openScreen(of peer: PairedPeer, host: String, port: UInt16, settings: ScreenSettings = ScreenSettings(),
                    control: Bool) async throws -> RemoteScreen {
        let session = try await openSession(to: peer, host: host, port: port)
        guard session.has(Caps.screen) else {
            session.channel.close()
            throw FerryError.remote(code: "unsupported", message: nil)
        }
        session.channel.channel.setTimeout(15)
        var start = settings.clamped.json
        start["t"] = "screen-start"
        start["control"] = control
        try await session.channel.send(start)
        let reply: [String: Any]
        do {
            reply = try await session.channel.expect("ok")
        } catch {
            session.channel.close()
            throw error
        }
        return RemoteScreen(channel: session.channel, control: reply["control"] as? Bool ?? false,
                            width: reply["w"] as? Int ?? 0, height: reply["h"] as? Int ?? 0,
                            canConfigure: session.has(Caps.screenConfig))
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

    /// Druga strona przyjmuje zmianę ustawień w trakcie (inaczej trzeba połączyć się ponownie).
    let canConfigure: Bool

    init(channel: SecureChannel, control: Bool, width: Int, height: Int, canConfigure: Bool = false) {
        self.channel = channel
        self.control = control
        self.width = width
        self.height = height
        self.canConfigure = canConfigure
    }

    /// Nowa rozdzielczość / FPS / jakość bez ponownego łączenia.
    func configure(_ settings: ScreenSettings) async {
        guard canConfigure else { return }
        var message = settings.clamped.json
        message["t"] = "screen-config"
        try? await channel.send(message)
    }

    /// Odbiera klatki aż do zamknięcia. Potwierdza (`ack`) zaraz po odebraniu — wyświetlanie nie hamuje nadawcy.
    func receiveFrames(_ onFrame: @escaping @Sendable (ScreenFrame) async -> Void) async throws {
        while true {
            channel.channel.setTimeout(30)
            let header = try await channel.expect("frame")
            guard case let .chunk(jpeg) = try await channel.receive() else { throw FerryError.protocolViolation("klatka") }
            try await channel.send(["t": "ack"])
            await onFrame(ScreenFrame(jpeg: jpeg, width: header["w"] as? Int ?? 0, height: header["h"] as? Int ?? 0))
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

/// Ustawienia zmieniane w trakcie przez klienta, czytane przez wątek wysyłający klatki.
final class SettingsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: ScreenSettings

    init(_ value: ScreenSettings) {
        current = value
    }

    var value: ScreenSettings {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }
}

