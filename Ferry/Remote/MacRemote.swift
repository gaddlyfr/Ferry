import AppKit
import ApplicationServices
import ScreenCaptureKit
import VideoToolbox

/// Uprawnienia macOS potrzebne do podglądu ekranu i sterowania.
enum RemotePermissions {
    static var canCaptureScreen: Bool { CGPreflightScreenCaptureAccess() }
    static var canControl: Bool { AXIsProcessTrusted() }

    static func requestScreenCapture() {
        if !CGRequestScreenCaptureAccess() { open("Privacy_ScreenCapture") }
    }

    static func requestControl() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) { open("Privacy_Accessibility") }
    }

    static func open(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
    }
}

/// Ekrany tego Maca w kolejności protokołu (PROTOCOL 7.3): id 0 = główny, pozostałe od lewej.
enum MacDisplays {
    struct Entry {
        let info: DisplayInfo
        let displayID: CGDirectDisplayID
        /// Współrzędne globalne z lewego górnego rogu ekranu głównego (jak CGEvent).
        let bounds: CGRect
    }

    static func list() -> [Entry] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        let main = CGMainDisplayID()
        // Lustrzane kopie pomijamy (ten sam obraz).
        let ordered = ids.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }.sorted { a, b in
            if (a == main) != (b == main) { return a == main }
            let fa = CGDisplayBounds(a), fb = CGDisplayBounds(b)
            return fa.minX != fb.minX ? fa.minX < fb.minX : fa.minY < fb.minY
        }
        let names = Dictionary(NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, String)? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return (CGDirectDisplayID(number.uint32Value), screen.localizedName)
        }, uniquingKeysWith: { first, _ in first })
        return ordered.prefix(16).enumerated().map { index, id in
            let mode = CGDisplayCopyDisplayMode(id)
            let bounds = CGDisplayBounds(id)
            let name = names[id].flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Ekran \(index + 1)")
            return Entry(info: DisplayInfo(id: index, name: String(name.prefix(64)), width: mode?.pixelWidth ?? Int(bounds.width),
                                           height: mode?.pixelHeight ?? Int(bounds.height), main: id == main, frame: Box(bounds)),
                         displayID: id, bounds: bounds)
        }
    }

    /// Ekran o danym id; nieznany → główny.
    static func entry(_ id: Int) -> Entry? {
        let all = list()
        return all.first { $0.info.id == id } ?? all.first
    }
}

/// Klatki wybranego ekranu: ciągły strumień ScreenCaptureKit (wymaga zgody „Nagrywanie ekranu”).
/// Strumień podaje klatkę tylko przy zmianie obrazu — przy nieruchomym ekranie wysyłamy ostatnią rzadziej.
final class ScreenCapturer: NSObject, ScreenSource, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var stream: SCStream?
    /// Filtr i ustawienia bieżącego strumienia — do jednorazowego zrzutu, gdy strumień nie oddaje pierwszej klatki.
    private var streamFilter: SCContentFilter?
    private var streamConfig: SCStreamConfiguration?
    private var streamSize: (width: Int, fps: Int, display: CGDirectDisplayID)?
    /// Obszar ekranu z podglądu — do przeliczania współrzędnych myszy (`move`).
    private var bounds = CGDisplayBounds(CGMainDisplayID())

    var displays: [DisplayInfo] { MacDisplays.list().map(\.info) }

    var currentBounds: CGRect {
        lock.lock()
        defer { lock.unlock() }
        return bounds
    }
    private var latest: CVPixelBuffer?
    private var sequence = 0
    private var delivered = 0
    private let queue = DispatchQueue(label: "ferry.capture")

    private var lastFrame: ScreenFrame?
    private let encoder = HardwareJPEG()
    private let h264 = H264Encoder()
    private var keyRequested = false

    var supportsH264: Bool { true }

    func requestKeyframe() {
        lock.lock()
        keyRequested = true
        lock.unlock()
        h264.requestKeyframe()
    }

    /// Czekanie na pierwszą klatkę świeżo uruchomionego strumienia. ScreenCaptureKit po dłuższej przerwie startuje
    /// wolno — 3 s nie wystarczały (pierwsze sterowanie z PC kończyło się zerwaniem). PC czeka na odpowiedź 15 s.
    static let firstFrameWait: TimeInterval = 8

    func capture(_ settings: ScreenSettings, codec: ScreenCodec) async throws -> ScreenFrame {
        guard codec == .h264 else { return try await captureJPEG(settings) }
        try await ensureStream(settings)
        await primeFirstFrame()
        let deadline = Date().addingTimeInterval(latestBuffer() == nil ? Self.firstFrameWait : max(2 / Double(settings.fps), 0.05))
        while Date() < deadline {
            lock.lock()
            // Prośba o klatkę kluczową (wysyłana przed pierwszą klatką) to nie obraz — bez `latest` czekamy dalej.
            // Wcześniej pętla kończyła się od razu i pierwszy podgląd ze sterowaniem dostawał „Brak ekranu”.
            let fresh = latest != nil && (sequence > delivered || keyRequested)
            lock.unlock()
            if fresh { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        lock.lock()
        let buffer = latest
        let fresh = sequence > delivered || keyRequested
        delivered = sequence
        keyRequested = false
        lock.unlock()
        guard let buffer else { throw FerryError.remote(code: "io", message: String(localized: "Brak ekranu do udostępnienia.")) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard fresh else { return ScreenFrame(jpeg: Data(), width: width, height: height, isRepeat: true, codec: .h264, isKey: false) }
        guard let (data, isKey) = h264.encode(buffer, fps: settings.fps, quality: settings.quality) else {
            throw FerryError.remote(code: "io", message: nil)
        }
        return ScreenFrame(jpeg: data, width: width, height: height, codec: .h264, isKey: isKey)
    }

    private func captureJPEG(_ settings: ScreenSettings) async throws -> ScreenFrame {
        try await ensureStream(settings)
        await primeFirstFrame()
        // Czekamy na nową klatkę (najwyżej dwa okresy); brak = obraz się nie zmienił → powtórka bez kodowania.
        let deadline = Date().addingTimeInterval(latestBuffer() == nil ? Self.firstFrameWait : max(2 / Double(settings.fps), 0.05))
        while Date() < deadline {
            lock.lock()
            let fresh = sequence > delivered
            lock.unlock()
            if fresh { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        lock.lock()
        let buffer = latest
        let fresh = sequence > delivered
        delivered = sequence
        let previous = lastFrame
        lock.unlock()
        if !fresh, var previous {
            previous.isRepeat = true
            return previous
        }
        guard let buffer else { throw FerryError.remote(code: "io", message: String(localized: "Brak ekranu do udostępnienia.")) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        // Sprzętowy JPEG (VideoToolbox), za duży (> 1 MiB) — niższa jakość; zapasowo zwykłe kodowanie.
        for quality in [settings.quality, settings.quality * 0.7, 0.3] {
            if let jpeg = encoder.encode(buffer, quality: quality) ?? Self.softwareJPEG(buffer, quality: quality), jpeg.count < 1_000_000 {
                let frame = ScreenFrame(jpeg: jpeg, width: width, height: height)
                lock.lock()
                lastFrame = frame
                lock.unlock()
                return frame
            }
        }
        throw FerryError.remote(code: "too-big", message: nil)
    }

    static func softwareJPEG(_ buffer: CVPixelBuffer, quality: Double) -> Data? {
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
        return image.flatMap { jpeg($0, quality: quality) }
    }

    /// Nieruchomy ekran (np. ktoś steruje Makiem z PC i nic się tu nie rusza): ScreenCaptureKit nie oddaje pierwszej
    /// klatki, dopóki obraz się nie zmieni — PC dostawał „Brak ekranu do udostępnienia” albo zerwane połączenie.
    /// Po krótkiej chwili bierzemy jednorazowy zrzut tym samym filtrem i ustawieniami; dalej działa strumień.
    private func primeFirstFrame() async {
        let until = Date().addingTimeInterval(Self.streamFirstFrameGrace)
        while latestBuffer() == nil, Date() < until { try? await Task.sleep(nanoseconds: 20_000_000) }
        lock.lock()
        let filter = streamFilter, config = streamConfig, missing = latest == nil
        lock.unlock()
        guard missing, let filter, let config,
              let sample = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config),
              let buffer = sample.imageBuffer else { return }
        lock.lock()
        if latest == nil {
            latest = buffer
            sequence += 1
        }
        lock.unlock()
    }

    /// Ile czekamy na pierwszą klatkę ze strumienia, zanim weźmiemy zrzut.
    static let streamFirstFrameGrace: TimeInterval = 1

    private func latestBuffer() -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    /// Uruchamia strumień albo zmienia jego rozmiar / częstotliwość; inny ekran = nowy strumień.
    private func ensureStream(_ settings: ScreenSettings) async throws {
        let chosen = MacDisplays.entry(settings.display)
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let wantedID = chosen?.displayID ?? CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == wantedID })
            ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
            throw FerryError.remote(code: "io", message: String(localized: "Brak ekranu do udostępnienia."))
        }
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
        }
        let scale = screen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let width = min(settings.maxWidth, Int(Double(display.width) * scale))
        lock.lock()
        let current = streamSize
        var running = stream
        bounds = CGDisplayBounds(display.displayID)
        lock.unlock()
        if let current, current.width == width, current.fps == settings.fps, current.display == display.displayID, running != nil { return }
        if let current, current.display != display.displayID, let old = running {
            // Inny ekran: zatrzymujemy stary strumień, nowy zacznie od świeżej klatki (H.264 — kluczowej).
            lock.lock()
            stream = nil
            latest = nil
            lastFrame = nil
            lock.unlock()
            try? await old.stopCapture()
            running = nil
            requestKeyframe()
        }
        let config = SCStreamConfiguration()
        config.width = width
        config.height = Int((Double(display.height) / Double(display.width) * Double(width)).rounded())
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(settings.fps))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.queueDepth = 4
        let filter = SCContentFilter(display: display, excludingWindows: [])
        lock.lock()
        streamFilter = filter
        streamConfig = config
        lock.unlock()
        if let running {
            try await running.updateConfiguration(config)
        } else {
            let stream = SCStream(filter: filter, configuration: config, delegate: nil)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
            lock.lock()
            self.stream = stream
            lock.unlock()
        }
        lock.lock()
        streamSize = (width, settings.fps, display.displayID)
        lock.unlock()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = (attachments.first?[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)), status == .complete,
              let buffer = sampleBuffer.imageBuffer else { return }
        lock.lock()
        latest = buffer
        sequence += 1
        lock.unlock()
    }

    /// Koniec podglądu — strumień przestaje działać (zielona/fioletowa kropka nagrywania znika).
    func stop() {
        lock.lock()
        let running = stream
        stream = nil
        streamFilter = nil
        streamConfig = nil
        streamSize = nil
        latest = nil
        lastFrame = nil
        lock.unlock()
        Task { try? await running?.stopCapture() }
    }

    static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

/// Wykonuje zdarzenia myszy i klawiatury z drugiego komputera (CGEvent, wymaga zgody „Dostępność”).
final class InputInjector: InputSink, @unchecked Sendable {
    /// Zamiana Ctrl ↔ ⌘, gdy steruje komputer z Windows. Czytane z wątków sieci — zwykła wartość pod blokadą,
    /// nie odczyt z modelu (MainActor), który poza wątkiem głównym kończył się awarią.
    var swapCommandControl: Bool {
        get { lock.withLock { swapKeys } }
        set { lock.withLock { swapKeys = newValue } }
    }
    private var swapKeys = true
    /// Ekran oglądany w podglądzie — współrzędne `move` są względem niego (PROTOCOL 7.3).
    var viewBounds: () -> CGRect = { CGDisplayBounds(CGMainDisplayID()) }

    private let lock = NSLock()
    private var buttonsDown: Set<Int> = []
    private var modifiers: Set<String> = []
    /// Wciśnięte klawisze (powtórzenie = autorepeat, puszczenie wszystkich na koniec sesji).
    private var keysDown: Set<String> = []
    /// Ostatnia pozycja ustawiona przez drugi komputer. Kliknięcia i ruchy względne liczymy od niej, nie od
    /// systemowej pozycji kursora — ta nadąża za wysłanymi zdarzeniami z opóźnieniem (klik trafiał obok, ruch się gubił).
    private var cursor: CGPoint?
    /// Ułamki przewijania w pikselach (gładzik po drugiej stronie wysyła np. 0,1 linii = 1 piksel).
    private var scrollRest = (dx: 0.0, dy: 0.0)
    /// Pikseli na linię — tak samo liczy nadawca na Macu (punkty gładzika / 10).
    static let pixelsPerLine = 10.0
    /// Ostatnie przewinięcie ułamkiem linii — w trakcie gestu gładzika pełna linia też idzie w pikselach.
    private var lastSmoothScroll = Date.distantPast
    /// Własne źródło zdarzeń bez „wyciszania” po przesunięciu kursora (inaczej pierwsze ruchy po wjeździe ginęły).
    private let source: CGEventSource? = {
        let source = CGEventSource(stateID: .combinedSessionState)
        source?.localEventsSuppressionInterval = 0
        return source
    }()
    private var lastClick: (date: Date, button: Int, location: CGPoint, count: Int)?
    private var shared: (edge: ScreenEdge, onLeave: @Sendable (Double) -> Void)?
    /// Wspólna mysz: ekran wjazdu (tylko przez jego krawędź `edge` kursor wraca) i wszystkie ekrany, po których chodzi.
    /// Trwa sesja wspólnej myszy (od `beginShared` do `endShared`) — także po powrocie kursora (`shared` już nil).
    private var sharedSession = false
    private var sharedEntry = CGRect.zero
    private var sharedDisplays: [CGRect] = []
    // Przeciąganie plików przez krawędź (PROTOCOL 7.5).
    private var dragBatch: String?
    private var dragHeld = false
    private var dragPressed = false

    private var screen: CGRect { CGDisplayBounds(CGMainDisplayID()) }
    private var location: CGPoint { cursor ?? CGEvent(source: nil)?.location ?? .zero }

    /// Modyfikatory wciśnięte przez drugi komputer — także dla myszy (⇧-klik, ⌘-klik).
    private var flags: CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers.contains("ShiftLeft") || modifiers.contains("ShiftRight") { flags.insert(.maskShift) }
        if modifiers.contains("ControlLeft") || modifiers.contains("ControlRight") { flags.insert(.maskControl) }
        if modifiers.contains("AltLeft") || modifiers.contains("AltRight") { flags.insert(.maskAlternate) }
        if modifiers.contains("MetaLeft") || modifiers.contains("MetaRight") { flags.insert(.maskCommand) }
        return flags
    }

    func apply(_ event: InputEvent, from peer: PairedPeer) {
        lock.lock()
        defer { lock.unlock() }
        switch event {
        case let .move(x, y):
            let bounds = viewBounds()
            moveTo(CGPoint(x: bounds.minX + x * bounds.width, y: bounds.minY + y * bounds.height))
        case let .relative(dx, dy):
            relative(dx: dx, dy: dy)
        case let .button(button, down):
            click(button, down: down)
        case let .scroll(dx, dy):
            scroll(dx: dx, dy: dy)
        case let .key(code, down):
            key(peer.platform == "windows" && swapKeys ? KeyMap.swapped(code) : code, down: down)
        }
    }

    private func moveTo(_ point: CGPoint) {
        let previous = location
        cursor = point
        let type: CGEventType = buttonsDown.contains(0) ? .leftMouseDragged : buttonsDown.contains(1) ? .rightMouseDragged
            : buttonsDown.isDisjoint(with: [2, 3, 4]) ? .mouseMoved : .otherMouseDragged
        let button: CGMouseButton = buttonsDown.contains(1) ? .right : buttonsDown.isDisjoint(with: [2, 3, 4]) ? .left : .center
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
        // Przesunięcie też w polach delta — część programów (np. przeciąganie suwaków, gry) czyta tylko je.
        event.setDoubleValueField(.mouseEventDeltaX, value: point.x - previous.x)
        event.setDoubleValueField(.mouseEventDeltaY, value: point.y - previous.y)
        event.flags = flags
        event.postInjected()
    }

    private func scroll(dx: Double, dy: Double) {
        // Kółko myszy (całe linie): zwykłe przewijanie liniami, z przyspieszeniem systemu.
        let smooth = dx != dx.rounded() || dy != dy.rounded()
        if smooth { lastSmoothScroll = Date() }
        if !smooth, Date().timeIntervalSince(lastSmoothScroll) > 0.3 {
            scrollRest = (0, 0)
            let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: Int32(-dy), wheel2: Int32(-dx), wheel3: 0)
            event?.flags = flags
            event?.postInjected()
            return
        }
        // Gładzik (ułamki linii): płynnie, w pikselach — wcześniej zaokrąglane do całych linii przewijało skokami.
        scrollRest.dx += dx * Self.pixelsPerLine
        scrollRest.dy += dy * Self.pixelsPerLine
        let pixels = (dx: scrollRest.dx.rounded(.towardZero), dy: scrollRest.dy.rounded(.towardZero))
        guard pixels.dx != 0 || pixels.dy != 0 else { return }
        scrollRest.dx -= pixels.dx
        scrollRest.dy -= pixels.dy
        let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(-pixels.dy), wheel2: Int32(-pixels.dx),
                            wheel3: 0)
        event?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event?.flags = flags
        event?.postInjected()
    }

    /// Kursor wjechał z plikami — czekamy na nie z „wirtualnie” wciśniętym przyciskiem (tu jeszcze niewciśniętym).
    func drag(batch: String, names: [String]) {
        lock.lock()
        dragBatch = batch
        dragHeld = true
        dragPressed = false
        lock.unlock()
    }

    /// Pliki dotarły, a przycisk po drugiej stronie wciąż wciśnięty — można zacząć przeciąganie tutaj.
    func claimDrag(_ batch: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return dragBatch == batch && dragHeld && !dragPressed && shared != nil
    }

    /// Wciska lewy przycisk w miejscu kursora (trafia w okienko przeciągania pod nim).
    func pressForDrag() {
        lock.lock()
        defer { lock.unlock() }
        guard dragBatch != nil, dragHeld else { return }
        dragPressed = true
        click(0, down: true)
    }

    /// Przeciąganie nie wyszło (np. okienko nie dostało kliknięcia) — puszczamy przycisk.
    func cancelDrag() {
        lock.lock()
        defer { lock.unlock() }
        if dragPressed, buttonsDown.contains(0) { click(0, down: false) }
        dragBatch = nil
        dragPressed = false
    }

    private func click(_ button: Int, down: Bool) {
        // Przeciąganie z drugiego komputera, zanim pliki dotarły: przycisk nie był tu wciśnięty — tylko zapamiętujemy puszczenie.
        if button == 0, !down, dragBatch != nil, !dragPressed {
            dragHeld = false
            return
        }
        if button == 0, !down {
            dragBatch = nil
            dragPressed = false
        }
        let point = location
        let (type, cgButton): (CGEventType, CGMouseButton) = switch button {
        case 1: (down ? .rightMouseDown : .rightMouseUp, .right)
        case 2, 3, 4: (down ? .otherMouseDown : .otherMouseUp, .center)
        default: (down ? .leftMouseDown : .leftMouseUp, .left)
        }
        if down {
            buttonsDown.insert(button)
            // Podwójne kliknięcie: ten sam przycisk, blisko i szybko.
            if let last = lastClick, last.button == button, Date().timeIntervalSince(last.date) < NSEvent.doubleClickInterval,
               hypot(last.location.x - point.x, last.location.y - point.y) < 5 {
                lastClick = (Date(), button, point, last.count + 1)
            } else {
                lastClick = (Date(), button, point, 1)
            }
        } else {
            buttonsDown.remove(button)
        }
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: cgButton)
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(lastClick?.count ?? 1))
        // Boczne przyciski (wstecz / dalej) to w macOS „inne” przyciski o numerach 3 i 4.
        if button >= 2 { event?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button)) }
        event?.flags = flags
        event?.postInjected()
    }

    private func key(_ code: String, down: Bool) {
        if let media = KeyMap.mediaByCode[code] {
            if down { keysDown.insert(code) } else { keysDown.remove(code) }
            Self.postMediaKey(media, down: down)
            return
        }
        guard let virtualKey = KeyMap.macKey(for: code) else { return }
        if KeyMap.modifierCodes.contains(code) {
            if down { modifiers.insert(code) } else { modifiers.remove(code) }
        }
        let repeated = down && keysDown.contains(code)
        if down { keysDown.insert(code) } else { keysDown.remove(code) }
        let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(virtualKey), keyDown: down)
        if repeated, !KeyMap.modifierCodes.contains(code) { event?.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        event?.flags = flags
        event?.postInjected()
    }

    /// Klawisz multimedialny (głośność, odtwarzanie) — w macOS zdarzenie systemowe NX_SYSDEFINED (podtyp 8), nie klawisz.
    static func postMediaKey(_ key: Int, down: Bool) {
        let state = down ? 0xA : 0xB
        let event = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
                                       timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: (key << 16) | (state << 8), data2: -1)
        event?.cgEvent?.postInjected()
    }

    /// Koniec sesji (podgląd ze sterowaniem albo wspólna mysz): puszczamy wszystko, co drugi komputer zostawił
    /// wciśnięte — inaczej np. zawieszony Ctrl zamieniał potem każde kliknięcie w menu kontekstowe.
    func releaseAll() {
        lock.lock()
        defer { lock.unlock() }
        dragBatch = nil
        dragPressed = false
        for button in buttonsDown { click(button, down: false) }
        for code in keysDown.union(modifiers) where KeyMap.macKey(for: code) != nil || KeyMap.mediaByCode[code] != nil {
            key(code, down: false)
        }
        keysDown = []
        modifiers = []
        cursor = nil
        scrollRest = (0, 0)
    }

    // MARK: Wspólna mysz (ten Mac jest sterowany)

    func beginShared(edge: ScreenEdge, position: Double, display: Int?, from peer: PairedPeer, onLeave: @escaping @Sendable (Double) -> Void) {
        // Z numerem ekranu: wjazd na ten ekran, ruch po wszystkich (PROTOCOL 6.5). Bez — jak wcześniej, tylko ekran główny.
        let entries = MacDisplays.list()
        let entry = display.flatMap { id in entries.first { $0.info.id == id } }
        lock.lock()
        defer { lock.unlock() }
        shared = (edge, onLeave)
        sharedSession = true
        let bounds = entry?.bounds ?? screen
        sharedEntry = bounds
        sharedDisplays = entry != nil ? entries.map(\.bounds) : [bounds]
        let p = min(max(position, 0), 1)
        let point: CGPoint = switch edge {
        case .left: CGPoint(x: bounds.minX + 2, y: bounds.minY + p * bounds.height)
        case .right: CGPoint(x: bounds.maxX - 3, y: bounds.minY + p * bounds.height)
        case .top: CGPoint(x: bounds.minX + p * bounds.width, y: bounds.minY + 2)
        case .bottom: CGPoint(x: bounds.minX + p * bounds.width, y: bounds.maxY - 3)
        }
        CGWarpMouseCursorPosition(point)
        // Po przeniesieniu kursora system chwilę ignoruje ruch myszy — to wyłącza tę przerwę.
        CGAssociateMouseAndMouseCursorPosition(1)
        cursor = point
        CursorRing.flash(at: point)
    }

    /// Ten Mac się blokuje / usypia, gdy steruje nim drugi komputer: kursor wraca do niego (`kvm-leave`).
    func leaveShared() {
        lock.lock()
        let leave = shared?.onLeave
        shared = nil
        lock.unlock()
        leave?(0.5)
    }

    func endShared() {
        lock.lock()
        // Po powrocie kursora `shared` jest już nil — liczy się sama sesja. Inaczej przycisk wciśnięty przy wyjeździe
        // (np. przeciąganie przez krawędź) zostawał tu wciśnięty na zawsze.
        let wasShared = sharedSession
        sharedSession = false
        shared = nil
        lock.unlock()
        // Puszczamy wszystko, co zostało wciśnięte (powrót z wciśniętym przyciskiem, zerwane połączenie w trakcie przeciągania).
        if wasShared { releaseAll() }
    }

    /// Ruch względny; przekroczenie krawędzi wejścia = powrót kursora na drugi komputer.
    private func relative(dx: Double, dy: Double) {
        let current = location
        let target = CGPoint(x: current.x + dx, y: current.y + dy)
        guard let (edge, onLeave) = shared else {
            let bounds = screen
            moveTo(CGPoint(x: min(max(target.x, bounds.minX), bounds.maxX - 1), y: min(max(target.y, bounds.minY), bounds.maxY - 1)))
            return
        }
        let displays = sharedDisplays.isEmpty ? [screen] : sharedDisplays
        // Powrót: kursor przekracza krawędź wjazdu (w jej zasięgu) i nie trafia na inny ekran tego Maca.
        if let left = SharedGeometry.leave(edge: edge, entry: sharedEntry, displays: displays, target: target) {
            shared = nil
            onLeave(left)
            return
        }
        moveTo(SharedGeometry.clamp(target, current: current, displays: displays))
    }
}

/// Sprzętowe kodowanie JPEG (VideoToolbox, na Apple Silicon w układzie multimediów). nil = niedostępne → kodowanie programowe.
final class HardwareJPEG: @unchecked Sendable {
    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var size = (0, 0)
    private var broken = false

    func encode(_ buffer: CVPixelBuffer, quality: Double) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard !broken else { return nil }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        if session == nil || size != (width, height) {
            if let session { VTCompressionSessionInvalidate(session) }
            session = nil
            var created: VTCompressionSession?
            let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_JPEG,
                                                    encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                    outputCallback: nil, refcon: nil, compressionSessionOut: &created)
            guard status == noErr, let created else {
                broken = true
                return nil
            }
            VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            session = created
            size = (width, height)
        }
        guard let session else { return nil }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: quality))
        var result: Data?
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: .zero, duration: .invalid,
                                                     frameProperties: nil, infoFlagsOut: nil) { status, _, sample in
            guard status == noErr, let sample, let block = CMSampleBufferGetDataBuffer(sample) else { return }
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            if CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer) == noErr,
               let pointer {
                result = Data(bytes: pointer, count: length)
            }
        }
        guard status == noErr else {
            broken = true
            return nil
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        // Poprawny JPEG zaczyna się od FF D8.
        guard let result, result.count > 2, result[result.startIndex] == 0xFF, result[result.startIndex + 1] == 0xD8 else { return nil }
        return result
    }
}


extension CGEvent {
    /// Zdarzenie od drugiego komputera: oznaczone, żeby wspólna mysz tego Maca go nie przechwytywała.
    func postInjected() {
        setIntegerValueField(.eventSourceUserData, value: SharedMouseController.marker)
        post(tap: .cghidEventTap)
    }
}

/// Geometria wspólnej myszy po stronie sterowanej (kilka ekranów) — testowana w `KvmLayoutTests`; 1:1 z `SharedGeometry` w C#.
enum SharedGeometry {
    /// Kursor w `target` wyjechał przez krawędź `edge` ekranu wjazdu → pozycja 0…1 wzdłuż tej krawędzi; nil = zostaje.
    static func leave(edge: ScreenEdge, entry: CGRect, displays: [CGRect], target: CGPoint) -> Double? {
        guard !displays.contains(where: { $0.contains(target) }) else { return nil }
        let p: Double? = switch edge {
        case .left where target.x < entry.minX && target.y >= entry.minY && target.y < entry.maxY: (target.y - entry.minY) / entry.height
        case .right where target.x >= entry.maxX && target.y >= entry.minY && target.y < entry.maxY: (target.y - entry.minY) / entry.height
        case .top where target.y < entry.minY && target.x >= entry.minX && target.x < entry.maxX: (target.x - entry.minX) / entry.width
        case .bottom where target.y >= entry.maxY && target.x >= entry.minX && target.x < entry.maxX: (target.x - entry.minX) / entry.width
        default: nil
        }
        return p.map { min(max($0, 0), 1) }
    }

    /// Punkt na którymś ekranie: `target`, jeśli na nim jest; inaczej przyciśnięty do ekranu, na którym był kursor.
    static func clamp(_ target: CGPoint, current: CGPoint, displays: [CGRect]) -> CGPoint {
        if displays.contains(where: { $0.contains(target) }) { return target }
        let home = displays.first { $0.contains(current) } ?? displays.min { distance($0, current) < distance($1, current) } ?? .zero
        return CGPoint(x: min(max(target.x, home.minX), home.maxX - 1), y: min(max(target.y, home.minY), home.maxY - 1))
    }

    private static func distance(_ rect: CGRect, _ point: CGPoint) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX), dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }
}
