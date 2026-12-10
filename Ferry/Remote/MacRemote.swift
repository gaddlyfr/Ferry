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

/// Klatki głównego ekranu: ciągły strumień ScreenCaptureKit (wymaga zgody „Nagrywanie ekranu”).
/// Strumień podaje klatkę tylko przy zmianie obrazu — przy nieruchomym ekranie wysyłamy ostatnią rzadziej.
final class ScreenCapturer: NSObject, ScreenSource, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var stream: SCStream?
    private var streamSize: (width: Int, fps: Int)?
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

    func capture(_ settings: ScreenSettings, codec: ScreenCodec) async throws -> ScreenFrame {
        guard codec == .h264 else { return try await captureJPEG(settings) }
        try await ensureStream(settings)
        let deadline = Date().addingTimeInterval(latestBuffer() == nil ? 3 : max(2 / Double(settings.fps), 0.05))
        while Date() < deadline {
            lock.lock()
            let fresh = sequence > delivered || keyRequested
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
        // Czekamy na nową klatkę (najwyżej dwa okresy); brak = obraz się nie zmienił → powtórka bez kodowania.
        let deadline = Date().addingTimeInterval(latestBuffer() == nil ? 3 : max(2 / Double(settings.fps), 0.05))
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

    private func latestBuffer() -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    /// Uruchamia strumień albo zmienia jego rozmiar / częstotliwość.
    private func ensureStream(_ settings: ScreenSettings) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
            throw FerryError.remote(code: "io", message: String(localized: "Brak ekranu do udostępnienia."))
        }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let width = min(settings.maxWidth, Int(Double(display.width) * scale))
        lock.lock()
        let current = streamSize
        let running = stream
        lock.unlock()
        if let current, current.width == width, current.fps == settings.fps, running != nil { return }
        let config = SCStreamConfiguration()
        config.width = width
        config.height = Int((Double(display.height) / Double(display.width) * Double(width)).rounded())
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(settings.fps))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.queueDepth = 4
        if let running {
            try await running.updateConfiguration(config)
        } else {
            let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: nil)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
            lock.lock()
            self.stream = stream
            lock.unlock()
        }
        lock.lock()
        streamSize = (width, settings.fps)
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
    /// Zamiana Ctrl ↔ ⌘, gdy steruje komputer z Windows.
    var swapCommandControl: () -> Bool = { true }

    private let lock = NSLock()
    private var buttonsDown: Set<Int> = []
    private var modifiers: Set<String> = []
    private var lastClick: (date: Date, button: Int, location: CGPoint, count: Int)?
    private var shared: (edge: ScreenEdge, onLeave: @Sendable (Double) -> Void)?

    private var screen: CGRect { CGDisplayBounds(CGMainDisplayID()) }
    private var location: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    func apply(_ event: InputEvent, from peer: PairedPeer) {
        lock.lock()
        defer { lock.unlock() }
        switch event {
        case let .move(x, y):
            let bounds = screen
            moveTo(CGPoint(x: bounds.minX + x * bounds.width, y: bounds.minY + y * bounds.height))
        case let .relative(dx, dy):
            relative(dx: dx, dy: dy)
        case let .button(button, down):
            click(button, down: down)
        case let .scroll(dx, dy):
            CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: Int32(-dy.rounded()), wheel2: Int32(-dx.rounded()),
                    wheel3: 0)?.post(tap: .cghidEventTap)
        case let .key(code, down):
            key(peer.platform == "windows" && swapCommandControl() ? KeyMap.swapped(code) : code, down: down)
        }
    }

    private func moveTo(_ point: CGPoint) {
        let type: CGEventType = buttonsDown.contains(0) ? .leftMouseDragged : buttonsDown.contains(1) ? .rightMouseDragged
            : buttonsDown.contains(2) ? .otherMouseDragged : .mouseMoved
        let button: CGMouseButton = buttonsDown.contains(1) ? .right : buttonsDown.contains(2) ? .center : .left
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)?.post(tap: .cghidEventTap)
    }

    private func click(_ button: Int, down: Bool) {
        let point = location
        let (type, cgButton): (CGEventType, CGMouseButton) = switch button {
        case 1: (down ? .rightMouseDown : .rightMouseUp, .right)
        case 2: (down ? .otherMouseDown : .otherMouseUp, .center)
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
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: cgButton)
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(lastClick?.count ?? 1))
        event?.post(tap: .cghidEventTap)
    }

    private func key(_ code: String, down: Bool) {
        guard let virtualKey = KeyMap.macByCode[code] else { return }
        if KeyMap.modifierCodes.contains(code) {
            if down { modifiers.insert(code) } else { modifiers.remove(code) }
        }
        let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(virtualKey), keyDown: down)
        var flags: CGEventFlags = []
        if modifiers.contains("ShiftLeft") || modifiers.contains("ShiftRight") { flags.insert(.maskShift) }
        if modifiers.contains("ControlLeft") || modifiers.contains("ControlRight") { flags.insert(.maskControl) }
        if modifiers.contains("AltLeft") || modifiers.contains("AltRight") { flags.insert(.maskAlternate) }
        if modifiers.contains("MetaLeft") || modifiers.contains("MetaRight") { flags.insert(.maskCommand) }
        event?.flags = flags
        event?.post(tap: .cghidEventTap)
    }

    // MARK: Wspólna mysz (ten Mac jest sterowany)

    func beginShared(edge: ScreenEdge, position: Double, from peer: PairedPeer, onLeave: @escaping @Sendable (Double) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        shared = (edge, onLeave)
        let bounds = screen
        let p = min(max(position, 0), 1)
        let point: CGPoint = switch edge {
        case .left: CGPoint(x: bounds.minX + 2, y: bounds.minY + p * bounds.height)
        case .right: CGPoint(x: bounds.maxX - 3, y: bounds.minY + p * bounds.height)
        case .top: CGPoint(x: bounds.minX + p * bounds.width, y: bounds.minY + 2)
        case .bottom: CGPoint(x: bounds.minX + p * bounds.width, y: bounds.maxY - 3)
        }
        CGWarpMouseCursorPosition(point)
    }

    func endShared() {
        lock.lock()
        let wasShared = shared != nil
        shared = nil
        let held = buttonsDown
        let keys = modifiers
        lock.unlock()
        guard wasShared else { return }
        // Puszczamy wszystko, co zostało wciśnięte (zerwane połączenie w trakcie przeciągania).
        for button in held { apply(.button(button, down: false), from: PairedPeer(id: "", name: "", platform: "mac", key: Data())) }
        for code in keys { apply(.key(code: code, down: false), from: PairedPeer(id: "", name: "", platform: "mac", key: Data())) }
    }

    /// Ruch względny; przekroczenie krawędzi wejścia = powrót kursora na drugi komputer.
    private func relative(dx: Double, dy: Double) {
        let bounds = screen
        let current = location
        let target = CGPoint(x: current.x + dx, y: current.y + dy)
        if let (edge, onLeave) = shared {
            let left: Double? = switch edge {
            case .left where target.x < bounds.minX: (target.y - bounds.minY) / bounds.height
            case .right where target.x >= bounds.maxX: (target.y - bounds.minY) / bounds.height
            case .top where target.y < bounds.minY: (target.x - bounds.minX) / bounds.width
            case .bottom where target.y >= bounds.maxY: (target.x - bounds.minX) / bounds.width
            default: nil
            }
            if let left {
                shared = nil
                onLeave(min(max(left, 0), 1))
                return
            }
        }
        moveTo(CGPoint(x: min(max(target.x, bounds.minX), bounds.maxX - 1), y: min(max(target.y, bounds.minY), bounds.maxY - 1)))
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

