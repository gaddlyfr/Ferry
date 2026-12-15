import Foundation

/// Zdarzenie myszy albo klawiatury przesyłane do drugiego komputera (PROTOCOL 6.4, 6.5).
enum InputEvent: Equatable, Sendable {
    /// Współrzędne 0…1 względem udostępnianego ekranu.
    case move(x: Double, y: Double)
    /// Ruch względny w punktach ekranu (wspólna mysz).
    case relative(dx: Double, dy: Double)
    /// 0 lewy, 1 prawy, 2 środkowy, 3 boczny „wstecz”, 4 boczny „dalej” (od Mac 2.3; starsze wersje pomijają 3 i 4).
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
            guard let b = json["b"] as? Int, (0...4).contains(b), let down = json["down"] as? Bool else { return nil }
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

enum ScreenEdge: String, CaseIterable, Sendable, Codable {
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
    var codec: ScreenCodec = .jpeg
    /// H.264: klatka kluczowa (od niej można zacząć dekodowanie).
    var isKey = true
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
    /// Ekran drugiego komputera (PROTOCOL 7.3): 0 = główny.
    var display: Int = 0

    /// Wartości w dozwolonych granicach.
    var clamped: ScreenSettings {
        ScreenSettings(maxWidth: min(max(maxWidth, 320), 3840), fps: min(max(fps, 1), 60), quality: min(max(quality, 0.2), 0.95),
                       display: min(max(display, 0), 15))
    }

    /// `display` zawsze — `screen-config` uzupełnia brakujące pola poprzednimi wartościami (powrót na ekran 0 musi dojść).
    var json: [String: Any] { ["maxWidth": maxWidth, "fps": fps, "quality": quality, "display": display] }

    /// Pola z wiadomości; brakujące — z `base` (stare wersje nie wysyłają fps, jakości ani ekranu).
    init(json: [String: Any], base: ScreenSettings) {
        maxWidth = (json["maxWidth"] as? NSNumber)?.intValue ?? base.maxWidth
        fps = (json["fps"] as? NSNumber)?.intValue ?? base.fps
        quality = (json["quality"] as? NSNumber)?.doubleValue ?? base.quality
        display = (json["display"] as? NSNumber)?.intValue ?? base.display
        self = clamped
    }

    init(maxWidth: Int = 1920, fps: Int = 30, quality: Double = 0.6, display: Int = 0) {
        self.maxWidth = maxWidth
        self.fps = fps
        self.quality = quality
        self.display = display
    }

    /// Zapisane ustawienia sprzed 1.4 nie mają `display`.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        maxWidth = try container.decodeIfPresent(Int.self, forKey: .maxWidth) ?? 1920
        fps = try container.decodeIfPresent(Int.self, forKey: .fps) ?? 30
        quality = try container.decodeIfPresent(Double.self, forKey: .quality) ?? 0.6
        display = try container.decodeIfPresent(Int.self, forKey: .display) ?? 0
    }

    /// Domyślne dla starych klientów (1.1.0 nie wysyłały fps ani jakości).
    static let legacy = ScreenSettings(maxWidth: 1600, fps: 15, quality: 0.6)
}

/// Ekran do wyboru w podglądzie (PROTOCOL 7.3). `id` = numer w `ScreenSettings.display`.
struct DisplayInfo: Equatable, Sendable, Identifiable {
    var id: Int
    var name: String
    var width: Int
    var height: Int
    var main: Bool
    /// Położenie i rozmiar w układzie pulpitu (jednostki systemu: Mac — punkty, Windows — piksele; PROTOCOL 7.3).
    /// Razem pokazują, jak stoją monitory — do układu wspólnej myszy. nil = starsza wersja bez tego pola.
    var frame: Box? = nil

    var json: [String: Any] {
        var json: [String: Any] = ["id": id, "name": name, "w": width, "h": height, "main": main]
        if let frame { json["frame"] = [frame.x, frame.y, frame.w, frame.h] }
        return json
    }

    private static func parseFrame(_ value: Any?) -> Box? {
        guard let numbers = value as? [NSNumber], numbers.count == 4 else { return nil }
        let v = numbers.map(\.intValue)
        guard v[2] > 0, v[3] > 0, v.allSatisfy({ abs($0) <= 1_000_000 }) else { return nil }
        return Box(v[0], v[1], v[2], v[3])
    }

    static func parseList(_ json: [String: Any]) -> [DisplayInfo] {
        (json["list"] as? [[String: Any]] ?? []).compactMap { item in
            guard let id = (item["id"] as? NSNumber)?.intValue, (0...15).contains(id) else { return nil }
            return DisplayInfo(id: id, name: String((item["name"] as? String ?? String(localized: "Ekran \(id + 1)")).prefix(64)),
                               width: max(0, (item["w"] as? NSNumber)?.intValue ?? 0), height: max(0, (item["h"] as? NSNumber)?.intValue ?? 0),
                               main: item["main"] as? Bool ?? false, frame: parseFrame(item["frame"]))
        }
    }
}

/// Źródło klatek (na Macu: ScreenCaptureKit; w testach: obrazek testowy).
protocol ScreenSource: Sendable {
    /// Klatka w danym kodeku (H.264 tylko, gdy `supportsH264`).
    func capture(_ settings: ScreenSettings, codec: ScreenCodec) async throws -> ScreenFrame
    /// Podgląd się skończył — można zatrzymać przechwytywanie.
    func stop()
    var supportsH264: Bool { get }
    /// Następna klatka H.264 ma być kluczowa (nowy oglądający, błąd dekodowania, zapchana kolejka).
    func requestKeyframe()
    /// Ekrany do wyboru (PROTOCOL 7.3); pusta lista = tylko główny.
    var displays: [DisplayInfo] { get }
}

extension ScreenSource {
    func stop() {}
    var supportsH264: Bool { false }
    func requestKeyframe() {}
    var displays: [DisplayInfo] { [] }
    func capture(_ settings: ScreenSettings) async throws -> ScreenFrame { try await capture(settings, codec: .jpeg) }
}

/// Wykonuje zdarzenia z drugiego komputera (na Macu: CGEvent).
protocol InputSink: AnyObject, Sendable {
    func apply(_ event: InputEvent, from peer: PairedPeer)
    /// Wspólna mysz: kursor wjeżdża przez `edge` ekranu `display` (id z `displays`; nil = jak przed 1.8.7: główny / cały pulpit)
    /// w miejscu `position` (0…1). `onLeave` — wyjechał z powrotem przez tę samą krawędź (pozycja 0…1).
    func beginShared(edge: ScreenEdge, position: Double, display: Int?, from peer: PairedPeer, onLeave: @escaping @Sendable (Double) -> Void)
    func endShared()
    /// Wspólna mysz: kursor wjechał z przeciąganymi plikami (PROTOCOL 7.5) — przycisk jest wciśnięty, pliki w drodze.
    func drag(batch: String, names: [String])
    /// Koniec sesji sterowania: puszcza przyciski i klawisze, które zostały wciśnięte.
    func releaseAll()
}

extension InputSink {
    func drag(batch: String, names: [String]) {}
    func releaseAll() {}
}

/// Co wolno drugiemu komputerowi na tym (ustawienia „Zezwalaj na…”).
struct RemoteAccess: Sendable {
    var view: Bool
    var control: Bool
    var source: ScreenSource?
    var sink: InputSink?
    /// Ten komputer sam steruje teraz wspólną myszą — cudzej nie przyjmuje (`kvm-busy`).
    var sharedBusy = false
}

enum RemoteKind: Sendable { case screen, shared }

/// Kolejka klatek H.264: nic nie ginie (klatki P zależą od poprzednich); przy zapchaniu — czyszczenie i klatka kluczowa.
actor FrameQueue {
    private var frames: [ScreenFrame] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var finished = false

    /// false = kolejka była zapchana i została wyczyszczona (trzeba wymusić klatkę kluczową).
    func push(_ frame: ScreenFrame, limit: Int) -> Bool {
        var ok = true
        if frames.count >= limit {
            frames.removeAll()
            ok = false
        }
        // Po wyczyszczeniu czekamy na klatkę kluczową — klatki P bez niej są bezużyteczne.
        if !ok || (frames.isEmpty && dropUntilKey) {
            dropUntilKey = !frame.isKey
            if !frame.isKey { return ok }
        }
        frames.append(frame)
        let ready = waiters
        waiters.removeAll()
        for waiter in ready { waiter.resume() }
        return ok
    }

    private var dropUntilKey = false

    func pop() async -> ScreenFrame? {
        while frames.isEmpty {
            if finished { return nil }
            await withCheckedContinuation { waiters.append($0) }
        }
        return frames.removeFirst()
    }

    func finish() {
        finished = true
        let ready = waiters
        waiters.removeAll()
        for waiter in ready { waiter.resume() }
    }
}
