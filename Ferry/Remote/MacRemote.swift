import AppKit
import ApplicationServices
import ScreenCaptureKit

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

/// Klatki głównego ekranu przez ScreenCaptureKit (wymaga zgody „Nagrywanie ekranu”).
final class ScreenCapturer: ScreenSource, @unchecked Sendable {
    private var cached: (content: SCShareableContent, date: Date)?
    private let lock = NSLock()

    func capture(maxWidth: Int) async throws -> ScreenFrame {
        let content = try await shareableContent()
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
            throw FerryError.remote(code: "io", message: String(localized: "Brak ekranu do udostępnienia."))
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let pixelWidth = Int(Double(display.width) * scale)
        let width = min(maxWidth, pixelWidth)
        config.width = width
        config.height = Int(Double(display.height) / Double(display.width) * Double(width))
        config.showsCursor = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        for quality in [0.6, 0.45, 0.3] {
            if let jpeg = Self.jpeg(image, quality: quality), jpeg.count < 1_000_000 {
                return ScreenFrame(jpeg: jpeg, width: image.width, height: image.height)
            }
        }
        throw FerryError.remote(code: "too-big", message: nil)
    }

    private func shareableContent() async throws -> SCShareableContent {
        lock.lock()
        if let cached, Date().timeIntervalSince(cached.date) < 5 {
            lock.unlock()
            return cached.content
        }
        lock.unlock()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        lock.lock()
        cached = (content, Date())
        lock.unlock()
        return content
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
