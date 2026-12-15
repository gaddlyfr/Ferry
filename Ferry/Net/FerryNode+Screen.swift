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

    /// Lista ekranów przed `screen-start` albo do układu wspólnej myszy (PROTOCOL 7.3); rozmowa trwa dalej.
    func serveDisplays(_ type: String, session: Session, peer: PairedPeer) async throws -> Bool {
        guard type == "displays" else { return false }
        let access = await MainActor.run { delegate?.node(self, remoteAccessFor: peer) }
        var list: [DisplayInfo] = []
        if session.has(Caps.displays), let access, access.view || access.control, let source = access.source { list = source.displays }
        try await session.channel.send(["t": "displays", "list": list.map(\.json)])
        return true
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
        let codec: ScreenCodec = json["codec"] as? String == "h264" && session.has(Caps.h264) && source.supportsH264 ? .h264 : .jpeg
        if codec == .h264 { source.requestKeyframe() }
        let start = settings.value
        let first: ScreenFrame
        do {
            first = try await source.capture(start, codec: codec)
        } catch {
            // Wcześniej błąd pierwszej klatki zamykał połączenie bez słowa („Połączenie zostało przerwane” na PC),
            // a uruchomione przechwytywanie zostawało włączone — dlatego druga próba się udawała.
            source.stop()
            Self.log.error("Podgląd ekranu: brak pierwszej klatki — \(error.localizedDescription, privacy: .public)")
            var message = String(localized: "Mac nie uruchomił przechwytywania ekranu. Spróbuj jeszcze raz.")
            if case let FerryError.remote(_, detail?) = error { message = detail }
            try await channel.send(["t": "error", "code": "io", "message": message])
            return
        }
        try await channel.send(["t": "ok", "control": control, "w": first.width, "h": first.height, "codec": codec.rawValue])
        await MainActor.run { delegate?.node(self, remoteSession: peer, kind: .screen, active: true) }
        defer {
            source.stop()
            if control { access.sink?.releaseAll() }
            Task { @MainActor in self.delegate?.node(self, remoteSession: peer, kind: .screen, active: false) }
        }

        let (acks, ackContinuation) = AsyncStream<Void>.makeStream()
        let slot = FrameSlot()
        let queue = FrameQueue()
        if codec == .h264 { _ = await queue.push(first, limit: .max) } else { await slot.put(first) }
        // Przechwytywanie + kodowanie: osobne zadanie, w tempie `fps`; nieruchomy obraz nie trafia dalej.
        let producer = Task {
            var lastProduced = Date()
            while !Task.isCancelled {
                let started = Date()
                let current = settings.value
                // H.264: przy nieruchomym obrazie co 5 s klatka kluczowa (podtrzymanie połączenia, nowy obraz dla dekodera).
                if codec == .h264, Date().timeIntervalSince(lastProduced) > 5 { source.requestKeyframe() }
                let frame = try await source.capture(current, codec: codec)
                if !frame.isRepeat {
                    lastProduced = Date()
                    if codec == .h264 {
                        // Kolejka dłuższa niż 1 s — sieć nie nadąża: czyścimy i zaczynamy od klatki kluczowej.
                        if await !queue.push(frame, limit: max(current.fps, 10)) { source.requestKeyframe() }
                    } else {
                        await slot.put(frame)
                    }
                }
                let wait = 1 / Double(current.fps) - Date().timeIntervalSince(started)
                if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            }
        }
        // Wysyłka: JPEG — najnowsza klatka; H.264 — wszystkie po kolei. Najwyżej `framesInFlight` bez potwierdzenia.
        let sender = Task {
            var iterator = acks.makeAsyncIterator()
            var inFlight = 0
            var lastSequence = 0
            while !Task.isCancelled {
                while inFlight >= Self.framesInFlight {
                    guard await iterator.next() != nil else { return }
                    inFlight -= 1
                }
                let frame: ScreenFrame
                if codec == .h264 {
                    guard let next = await queue.pop() else { return }
                    frame = next
                } else {
                    guard let (next, sequence) = await slot.next(after: lastSequence, heartbeat: 5) else { continue }
                    if sequence == lastSequence, Task.isCancelled { return }
                    lastSequence = sequence
                    frame = next
                }
                var header: [String: Any] = ["t": "frame", "w": frame.width, "h": frame.height]
                if codec == .h264 {
                    header["codec"] = "h264"
                    header["key"] = frame.isKey
                }
                try await channel.send(header)
                try await channel.send(chunk: frame.jpeg)
                inFlight += 1
            }
        }
        defer {
            producer.cancel()
            sender.cancel()
            ackContinuation.finish()
            Task {
                await slot.finish()
                await queue.finish()
            }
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
                if codec == .h264 { source.requestKeyframe() }
            case "keyframe":
                source.requestKeyframe()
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
        // Obie strony naraz nie sterują sobą nawzajem (PROTOCOL 6.5).
        guard !access.sharedBusy else {
            try await channel.send(["t": "error", "code": "kvm-busy"])
            return
        }
        try await channel.send(["t": "ok"])
        await MainActor.run { delegate?.node(self, remoteSession: peer, kind: .shared, active: true) }
        let display = (json["display"] as? NSNumber).map(\.intValue).flatMap { (0...15).contains($0) ? $0 : nil }
        sink.beginShared(edge: edge, position: (json["pos"] as? NSNumber)?.doubleValue ?? 0.5, display: display, from: peer) { position in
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
            case "drag" where session.has(Caps.kvmDrag) && Self.dragFolder(message["batch"] as? String) != nil:
                let names = (message["files"] as? [Any] ?? []).compactMap { $0 as? String }.prefix(1000)
                sink.drag(batch: message["batch"] as! String, names: Array(names))
            case "bye":
                return
            default:
                throw FerryError.protocolViolation("kvm")
            }
        }
    }

    /// Podgląd ekranu drugiego komputera (opcjonalnie ze sterowaniem).
    func openScreen(of peer: PairedPeer, host: String, port: UInt16, settings: ScreenSettings = ScreenSettings(),
                    codec: ScreenCodec = .h264, control: Bool) async throws -> RemoteScreen {
        let session = try await openSession(to: peer, host: host, port: port)
        guard session.has(Caps.screen) else {
            session.channel.close()
            throw FerryError.remote(code: "unsupported", message: nil)
        }
        session.channel.channel.setTimeout(15)
        let reply: [String: Any]
        var displays: [DisplayInfo] = []
        var wanted = settings.clamped
        do {
            if session.has(Caps.displays) {
                try await session.channel.send(["t": "displays"])
                displays = DisplayInfo.parseList(try await session.channel.expect("displays"))
            }
            // Zapamiętany ekran mógł zniknąć (odłączony monitor) — wtedy główny.
            if !displays.contains(where: { $0.id == wanted.display }) { wanted.display = 0 }
            var start = wanted.json
            start["t"] = "screen-start"
            start["control"] = control
            if codec == .h264, session.has(Caps.h264) { start["codec"] = "h264" }
            try await session.channel.send(start)
            reply = try await session.channel.expect("ok")
        } catch {
            session.channel.close()
            throw error
        }
        return RemoteScreen(channel: session.channel, control: reply["control"] as? Bool ?? false,
                            width: reply["w"] as? Int ?? 0, height: reply["h"] as? Int ?? 0,
                            canConfigure: session.has(Caps.screenConfig),
                            codec: ScreenCodec(rawValue: reply["codec"] as? String ?? "") ?? .jpeg,
                            displays: displays, display: wanted.display)
    }

    /// Ekrany drugiego komputera (do układu wspólnej myszy). Pusta lista = brak zgody albo starsza wersja.
    func displays(of peer: PairedPeer, host: String, port: UInt16) async throws -> [DisplayInfo] {
        let session = try await openSession(to: peer, host: host, port: port)
        defer { session.channel.close() }
        guard session.has(Caps.displays) else { return [] }
        session.channel.channel.setTimeout(10)
        try await session.channel.send(["t": "displays"])
        let list = DisplayInfo.parseList(try await session.channel.expect("displays"))
        try? await session.channel.send(["t": "bye"])
        return list
    }

    /// Wspólna mysz: kursor wjeżdża na ekran drugiego komputera.
    func openShared(with peer: PairedPeer, host: String, port: UInt16, edge: ScreenEdge, position: Double,
                    display: Int? = nil) async throws -> SharedInput {
        let session = try await openSession(to: peer, host: host, port: port)
        guard session.has(Caps.kvm) else {
            session.channel.close()
            throw FerryError.remote(code: "unsupported", message: nil)
        }
        session.channel.channel.setTimeout(10)
        var start: [String: Any] = ["t": "kvm-start", "edge": edge.rawValue, "pos": position]
        if let display { start["display"] = display } // ekran drugiej strony, przez którego krawędź wjeżdża kursor
        try await session.channel.send(start)
        do {
            _ = try await session.channel.expect("ok")
        } catch {
            session.channel.close()
            throw error
        }
        return SharedInput(channel: session.channel, canDrag: session.has(Caps.kvmDrag))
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

    /// Kodek wybrany przez drugą stronę.
    let codec: ScreenCodec

    /// Ekrany drugiego komputera (PROTOCOL 7.3) i wybrany na starcie.
    let displays: [DisplayInfo]
    let display: Int

    /// Zdarzenia sterowania — po kolei, ruchy łączone przy wolnej sieci.
    private let pump: InputPump

    init(channel: SecureChannel, control: Bool, width: Int, height: Int, canConfigure: Bool = false, codec: ScreenCodec = .jpeg,
         displays: [DisplayInfo] = [], display: Int = 0) {
        pump = InputPump { [channel] event in try await channel.send(event.json) }
        self.displays = displays
        self.display = display
        self.channel = channel
        self.control = control
        self.width = width
        self.height = height
        self.canConfigure = canConfigure
        self.codec = codec
    }

    /// H.264: dekoder się zgubił — proszę o klatkę kluczową.
    func requestKeyframe() async {
        guard codec == .h264 else { return }
        try? await channel.send(["t": "keyframe"])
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
            await onFrame(ScreenFrame(jpeg: jpeg, width: header["w"] as? Int ?? 0, height: header["h"] as? Int ?? 0,
                                      codec: header["codec"] as? String == "h264" ? .h264 : .jpeg, isKey: header["key"] as? Bool ?? true))
        }
    }

    func send(_ event: InputEvent) async {
        post(event)
    }

    /// Bez czekania — kolejność zachowana, bo kolejka jest jedna (wołać prosto z obsługi zdarzeń, nie z `Task {}`).
    func post(_ event: InputEvent) {
        guard control else { return }
        pump.push(event)
    }

    func close() {
        pump.finish()
        Task {
            try? await channel.send(["t": "bye"])
            channel.close()
        }
    }
}

/// Otwarta sesja wspólnej myszy po stronie sterującej.
final class SharedInput: @unchecked Sendable {
    let channel: SecureChannel
    /// Druga strona umie upuścić przeciągnięte pliki pod kursorem (PROTOCOL 7.5).
    let canDrag: Bool

    init(channel: SecureChannel, canDrag: Bool = false) {
        self.channel = channel
        self.canDrag = canDrag
    }

    func send(_ event: InputEvent) async throws {
        try await channel.send(event.json)
    }

    /// Co ile sekund podtrzymanie, gdy mysz stoi (strona sterowana zamyka sesję po 120 s ciszy).
    static let keepAliveInterval: TimeInterval = 30

    /// Podtrzymanie sesji (PROTOCOL 6.5): `input` z nieznanym rodzajem — każda wersja go pomija, nie rusza kursora
    /// i nie budzi ekranu drugiego komputera.
    func keepAlive() async throws {
        try await channel.send(["t": "input", "k": "ping"])
    }

    /// Kursor wjechał z przeciąganymi plikami; same pliki idą osobno (`files` z polem `drag` = batch).
    func sendDrag(batch: String, names: [String]) async throws {
        try await channel.send(["t": "drag", "batch": batch, "files": names])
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

