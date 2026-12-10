import AppKit
import ApplicationServices

/// Wspólna mysz i klawiatura po stronie sterującej (PROTOCOL 6.5): kursor wyjeżdża za ustawioną krawędź ekranu Maca
/// i steruje drugim komputerem. Wymaga zgody „Dostępność” (przechwytywanie zdarzeń).
@MainActor
final class SharedMouseController {
    /// Dokąd kursor ma „wyjeżdżać”: urządzenie + krawędź tego ekranu. nil = wyłączone.
    var target: () -> (peer: PairedPeer, host: String, port: UInt16, edge: ScreenEdge)? = { nil }
    var node: FerryNode?
    /// Zmiana stanu (do wskaźnika w pasku menu): nazwa sterowanego komputera albo nil.
    var onChange: ((String?) -> Void)?
    var onError: ((String) -> Void)?

    private(set) var activePeer: String?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var session: SharedInput?
    private var queue: AsyncStream<InputEvent>.Continuation?
    private var connecting = false
    private var cooldownUntil = Date.distantPast
    private var edge: ScreenEdge = .right

    var isRunning: Bool { tap != nil }

    /// Włącza nasłuch krawędzi (pasywny, zdarzenia przechodzą dalej). Zwraca false bez zgody „Dostępność”.
    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        guard AXIsProcessTrusted() else { return false }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .leftMouseDown, .leftMouseUp,
                                    .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .scrollWheel, .keyDown, .keyUp, .flagsChanged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let controller = Unmanaged<SharedMouseController>.fromOpaque(refcon).takeUnretainedValue()
            return MainActor.assumeIsolated { controller.handle(type, event) }
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return false }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        return true
    }

    func stop() {
        release(at: nil)
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
    }

    /// Wszystkie ekrany razem (kursor wyjeżdża za krawędź całego pulpitu).
    private var desktop: CGRect {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return ids.map(CGDisplayBounds).reduce(CGRect.null) { $0.union($1) }
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard activePeer != nil else {
            if type == .mouseMoved || type == .leftMouseDragged { checkEdge(event.location) }
            return Unmanaged.passUnretained(event)
        }
        forward(type, event)
        return nil // przechwycone — ten Mac ich nie dostaje
    }

    private func checkEdge(_ point: CGPoint) {
        guard !connecting, activePeer == nil, Date() > cooldownUntil, let target = target(), let node else { return }
        let bounds = desktop
        let position: Double? = switch target.edge {
        case .right where point.x >= bounds.maxX - 1: (point.y - bounds.minY) / bounds.height
        case .left where point.x <= bounds.minX: (point.y - bounds.minY) / bounds.height
        case .top where point.y <= bounds.minY: (point.x - bounds.minX) / bounds.width
        case .bottom where point.y >= bounds.maxY - 1: (point.x - bounds.minX) / bounds.width
        default: nil
        }
        guard let position else { return }
        connecting = true
        edge = target.edge
        Task {
            defer { connecting = false }
            do {
                let session = try await node.openShared(with: target.peer, host: target.host, port: target.port,
                                                        edge: target.edge.opposite, position: position)
                capture(session, peerName: target.peer.name)
            } catch {
                cooldownUntil = Date().addingTimeInterval(3)
                onError?(error.localizedDescription)
            }
        }
    }

    private func capture(_ session: SharedInput, peerName: String) {
        self.session = session
        activePeer = peerName
        // Kursor stoi w miejscu i znika; ruchy dalej przychodzą jako przesunięcia.
        CGAssociateMouseAndMouseCursorPosition(0)
        CGDisplayHideCursor(CGMainDisplayID())
        let (stream, continuation) = AsyncStream<InputEvent>.makeStream()
        queue = continuation
        Task {
            for await event in stream {
                do { try await session.send(event) } catch { break }
            }
        }
        Task {
            let position = await session.waitForLeave()
            release(at: position)
        }
        onChange?(peerName)
    }

    /// Oddaje kursor temu Macowi (przy krawędzi, w miejscu `position`).
    private func release(at position: Double?) {
        guard activePeer != nil else { return }
        queue?.finish()
        queue = nil
        session?.close()
        session = nil
        activePeer = nil
        CGAssociateMouseAndMouseCursorPosition(1)
        CGDisplayShowCursor(CGMainDisplayID())
        let bounds = desktop
        let p = min(max(position ?? 0.5, 0), 1)
        let inset: CGFloat = 40
        let point: CGPoint = switch edge {
        case .right: CGPoint(x: bounds.maxX - inset, y: bounds.minY + p * bounds.height)
        case .left: CGPoint(x: bounds.minX + inset, y: bounds.minY + p * bounds.height)
        case .top: CGPoint(x: bounds.minX + p * bounds.width, y: bounds.minY + inset)
        case .bottom: CGPoint(x: bounds.minX + p * bounds.width, y: bounds.maxY - inset)
        }
        CGWarpMouseCursorPosition(point)
        cooldownUntil = Date().addingTimeInterval(0.6)
        onChange?(nil)
    }

    private func forward(_ type: CGEventType, _ event: CGEvent) {
        let send: (InputEvent) -> Void = { [weak self] in self?.queue?.yield($0) }
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            send(.relative(dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY)))
        case .leftMouseDown: send(.button(0, down: true))
        case .leftMouseUp: send(.button(0, down: false))
        case .rightMouseDown: send(.button(1, down: true))
        case .rightMouseUp: send(.button(1, down: false))
        case .otherMouseDown: send(.button(2, down: true))
        case .otherMouseUp: send(.button(2, down: false))
        case .scrollWheel:
            let dy = event.getDoubleValueField(.scrollWheelEventDeltaAxis1)
            let dx = event.getDoubleValueField(.scrollWheelEventDeltaAxis2)
            if dx != 0 || dy != 0 { send(.scroll(dx: -dx, dy: -dy)) }
        case .keyDown, .keyUp:
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            // Awaryjny powrót: ⌃⌥⎋.
            if type == .keyDown, keyCode == 53, event.flags.contains(.maskControl), event.flags.contains(.maskAlternate) {
                release(at: nil)
                return
            }
            if let code = KeyMap.codeByMac[keyCode] { send(.key(code: code, down: type == .keyDown)) }
        case .flagsChanged:
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            guard let code = KeyMap.codeByMac[keyCode] else { return }
            let flag: CGEventFlags = switch code {
            case "ShiftLeft", "ShiftRight": .maskShift
            case "ControlLeft", "ControlRight": .maskControl
            case "AltLeft", "AltRight": .maskAlternate
            case "MetaLeft", "MetaRight": .maskCommand
            default: .maskAlphaShift
            }
            send(.key(code: code, down: event.flags.contains(flag)))
        default:
            break
        }
    }
}
