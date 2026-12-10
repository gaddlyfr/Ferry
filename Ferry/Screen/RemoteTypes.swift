import Foundation

/// Zdarzenie myszy albo klawiatury przesyłane do drugiego komputera (PROTOCOL 6.4, 6.5).
enum InputEvent: Equatable, Sendable {
    /// Współrzędne 0…1 względem udostępnianego ekranu.
    case move(x: Double, y: Double)
    /// Ruch względny w punktach ekranu (wspólna mysz).
    case relative(dx: Double, dy: Double)
    /// 0 lewy, 1 prawy, 2 środkowy.
    case button(Int, down: Bool)
    /// W liniach; dodatnie dy = w dół.
    case scroll(dx: Double, dy: Double)
    /// `code` jak `KeyboardEvent.code` (W3C).
    case key(code: String, down: Bool)

    var json: [String: Any] {
        switch self {
        case let .move(x, y): ["t": "input", "k": "move", "x": x, "y": y]
        case let .relative(dx, dy): ["t": "input", "k": "rel", "dx": dx, "dy": dy]
        case let .button(b, down): ["t": "input", "k": "button", "b": b, "down": down]
        case let .scroll(dx, dy): ["t": "input", "k": "scroll", "dx": dx, "dy": dy]
        case let .key(code, down): ["t": "input", "k": "key", "code": code, "down": down]
        }
    }

    init?(json: [String: Any]) {
        func number(_ key: String) -> Double? { (json[key] as? NSNumber)?.doubleValue }
        switch json["k"] as? String {
        case "move":
            guard let x = number("x"), let y = number("y") else { return nil }
            self = .move(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
        case "rel":
            guard let dx = number("dx"), let dy = number("dy") else { return nil }
            self = .relative(dx: min(max(dx, -2000), 2000), dy: min(max(dy, -2000), 2000))
        case "button":
            guard let b = json["b"] as? Int, (0...2).contains(b), let down = json["down"] as? Bool else { return nil }
            self = .button(b, down: down)
        case "scroll":
            self = .scroll(dx: min(max(number("dx") ?? 0, -50), 50), dy: min(max(number("dy") ?? 0, -50), 50))
        case "key":
            guard let code = json["code"] as? String, code.count <= 32, let down = json["down"] as? Bool else { return nil }
            self = .key(code: code, down: down)
        default:
            return nil
        }
    }
}

enum ScreenEdge: String, CaseIterable, Sendable {
    case left, right, top, bottom

    /// Krawędź, przez którą kursor wjeżdża na drugi ekran (prawa u mnie → lewa u niego).
    var opposite: ScreenEdge {
        switch self {
        case .left: .right
        case .right: .left
        case .top: .bottom
        case .bottom: .top
        }
    }
}

/// Klatka ekranu w JPEG.
struct ScreenFrame: Sendable {
    let jpeg: Data
    let width: Int
    let height: Int
    /// Obraz się nie zmienił od poprzedniej klatki — nie trzeba jej wysyłać.
    var isRepeat = false
}

/// Ostatnia gotowa klatka: przechwytywanie i wysyłanie działają równolegle, wysyłana jest zawsze najnowsza.
actor FrameSlot {
    private var frame: ScreenFrame?
    private var sequence = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func put(_ frame: ScreenFrame) {
        self.frame = frame
        sequence += 1
        let ready = waiters
        waiters.removeAll()
        for waiter in ready { waiter.resume() }
    }

    /// Najnowsza klatka nowsza niż `after`; gdy przez `heartbeat` nic nowego — ostatnia ponownie (podtrzymanie połączenia).
    func next(after: Int, heartbeat: TimeInterval) async -> (ScreenFrame, Int)? {
        if sequence > after, let frame { return (frame, sequence) }
        let deadline = Task {
            try? await Task.sleep(nanoseconds: UInt64(heartbeat * 1_000_000_000))
            self.wakeAll()
        }
        await withCheckedContinuation { waiters.append($0) }
        deadline.cancel()
        guard let frame else { return nil }
        return (frame, sequence)
    }

    private func wakeAll() {
        let ready = waiters
        waiters.removeAll()
        for waiter in ready { waiter.resume() }
    }

    func finish() {
        wakeAll()
    }
}

/// Ustawienia podglądu: rozdzielczość (szerokość), klatki na sekundę i jakość JPEG (PROTOCOL 6.4).
struct ScreenSettings: Equatable, Sendable, Codable {
    var maxWidth: Int = 1920
    var fps: Int = 30
    var quality: Double = 0.6

    /// Wartości w dozwolonych granicach.
    var clamped: ScreenSettings {
        ScreenSettings(maxWidth: min(max(maxWidth, 320), 3840), fps: min(max(fps, 1), 60), quality: min(max(quality, 0.2), 0.95))
    }

    var json: [String: Any] { ["maxWidth": maxWidth, "fps": fps, "quality": quality] }

    /// Pola z wiadomości; brakujące — z `base` (stare wersje nie wysyłają fps i jakości).
    init(json: [String: Any], base: ScreenSettings) {
        maxWidth = (json["maxWidth"] as? NSNumber)?.intValue ?? base.maxWidth
        fps = (json["fps"] as? NSNumber)?.intValue ?? base.fps
        quality = (json["quality"] as? NSNumber)?.doubleValue ?? base.quality
        self = clamped
    }

    init(maxWidth: Int = 1920, fps: Int = 30, quality: Double = 0.6) {
        self.maxWidth = maxWidth
        self.fps = fps
        self.quality = quality
    }

    /// Domyślne dla starych klientów (1.1.0 nie wysyłały fps ani jakości).
    static let legacy = ScreenSettings(maxWidth: 1600, fps: 15, quality: 0.6)
}

/// Źródło klatek (na Macu: ScreenCaptureKit; w testach: obrazek testowy).
protocol ScreenSource: Sendable {
    func capture(_ settings: ScreenSettings) async throws -> ScreenFrame
    /// Podgląd się skończył — można zatrzymać przechwytywanie.
    func stop()
}

extension ScreenSource {
    func stop() {}
}

/// Wykonuje zdarzenia z drugiego komputera (na Macu: CGEvent).
protocol InputSink: AnyObject, Sendable {
    func apply(_ event: InputEvent, from peer: PairedPeer)
    /// Wspólna mysz: kursor wjeżdża przez `edge` w miejscu `position` (0…1). `onLeave` — wyjechał z powrotem (pozycja 0…1).
    func beginShared(edge: ScreenEdge, position: Double, from peer: PairedPeer, onLeave: @escaping @Sendable (Double) -> Void)
    func endShared()
}

/// Co wolno drugiemu komputerowi na tym (ustawienia „Zezwalaj na…”).
struct RemoteAccess: Sendable {
    var view: Bool
    var control: Bool
    var source: ScreenSource?
    var sink: InputSink?
}

enum RemoteKind: Sendable { case screen, shared }
