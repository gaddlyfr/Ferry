import AppKit
import ApplicationServices

/// Wspólna mysz i klawiatura po stronie sterującej (PROTOCOL 6.5): kursor wyjeżdża za ustawioną krawędź ekranu Maca
/// i steruje drugim komputerem. Wymaga zgody „Dostępność” (przechwytywanie zdarzeń).
@MainActor
final class SharedMouseController {
    /// Dokąd kursor ma „wyjeżdżać”: urządzenie + układ ekranów (krawędź monitora i wspólny odcinek). nil = wyłączone.
    var target: () -> (peer: PairedPeer, host: String, port: UInt16, layout: KvmLayout)? = { nil }
    var node: FerryNode?
    /// Zmiana stanu (do wskaźnika w pasku menu): nazwa sterowanego komputera albo nil.
    var onChange: ((String?) -> Void)?
    var onError: ((String) -> Void)?

    private(set) var activePeer: String?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var session: SharedInput?
    private var pump: InputPump?
    private var keepAlive: Task<Void, Never>?
    private var connecting = false
    private var cooldownUntil = Date.distantPast
    private var layout: KvmLayout?
    /// Ruch zebrany w trakcie łączenia (kursor stoi przy krawędzi, ale delty płyną) — wysyłany na start sesji.
    private var pendingMove = (dx: 0.0, dy: 0.0)
    /// Gdzie stoi schowany kursor podczas sterowania — macOS potrafi go znów „przyczepić” do myszy, wtedy wraca tutaj.
    private var parked: CGPoint?
    /// Przeciąganie plików przez krawędź (PROTOCOL 7.5): licznik schowka przeciągania przy wciśnięciu przycisku
    /// i czy łapacz pod kursorem czeka na puszczenie.
    private var dragChangeCount = NSPasteboard(name: .drag).changeCount
    private var catching = false
    /// Znacznik naszych własnych zdarzeń (łapacz, zdarzenia od drugiego komputera) — przepuszczane bez zmian
    /// i bez sprawdzania krawędzi (inaczej sterowany Mac „odbijał” kursor z powrotem na drugi komputer).
    nonisolated static let marker: Int64 = 0x4645_5259

    var isRunning: Bool { tap != nil }
    /// Ten Mac jest teraz sterowany wspólną myszą drugiego komputera — sam nie przejmuje kursora.
    var suspended = false
    /// Kursor u drugiego komputera albo w drodze — wtedy nie przyjmujemy jego wspólnej myszy (`kvm-busy`).
    var isBusy: Bool { activePeer != nil || connecting }
    /// Kursor już schowany i odczepiony przy krawędzi, sesja jeszcze się łączy.
    private var hidden = false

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
        unhide()
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
    }

    /// Wszystkie ekrany razem (bez układu kursor wyjeżdża za krawędź całego pulpitu).
    static var desktop: CGRect { monitors.reduce(CGRect.null) { $0.union($1) } }

    /// Monitory we współrzędnych z lewego górnego rogu ekranu głównego (CGDisplayBounds).
    static var monitors: [CGRect] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return ids.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }.map(CGDisplayBounds)
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == Self.marker { return Unmanaged.passUnretained(event) }
        guard activePeer != nil else {
            if type == .leftMouseDown { dragChangeCount = NSPasteboard(name: .drag).changeCount }
            // Ruch zbierany tylko, gdy kursor jest już schowany (po powrocie kursora do pracy ruch należy do tego Maca).
            if connecting, hidden, type == .mouseMoved || type == .leftMouseDragged {
                pendingMove.dx += event.getDoubleValueField(.mouseEventDeltaX)
                pendingMove.dy += event.getDoubleValueField(.mouseEventDeltaY)
            }
            // Łączenie w toku z już schowanym kursorem: mysz należy do drugiego komputera (ruch zebrany wyżej), klawiatura jeszcze tutaj.
            if hidden, ![.keyDown, .keyUp, .flagsChanged].contains(type) { return nil }
            if type == .mouseMoved || type == .leftMouseDragged { checkEdge(event.location, dragging: type == .leftMouseDragged) }
            return Unmanaged.passUnretained(event)
        }
        // Puszczenie przycisku przy przeciąganiu plików: także tutaj, żeby trafiło w łapacz (Finder kończy przeciąganie).
        if type == .leftMouseUp, catching {
            forward(type, event)
            catching = false
            DropCatcher.shared.hide(after: 0.3)
            return Unmanaged.passUnretained(event)
        }
        forward(type, event)
        return nil // przechwycone — ten Mac ich nie dostaje
    }

    private func checkEdge(_ point: CGPoint, dragging: Bool) {
        guard !suspended, !connecting, activePeer == nil, Date() > cooldownUntil, let target = target(), let node else { return }
        guard let position = target.layout.exit(x: Int(point.x.rounded(.down)), y: Int(point.y.rounded(.down))) else { return }
        // Przy krawędzi z wciśniętym przyciskiem i plikami w schowku przeciągania — łapacz pod kursorem.
        let files = dragging ? DropCatcher.draggedFiles(since: dragChangeCount) : []
        if !files.isEmpty {
            DropCatcher.shared.show(at: point)
            wiggle(at: point, edge: target.layout.edge)
        }
        connecting = true
        pendingMove = (0, 0)
        layout = target.layout
        // Bez przeciągania kursor znika od razu (jak na Windows), a nie dopiero po połączeniu — przejście bez zatrzymania przy krawędzi.
        if !dragging {
            hide(at: point)
            // Wolne łączenie (słabe Wi-Fi, kilka adresów do sprawdzenia): mysz nie może być „zamrożona” — po chwili kursor
            // wraca do pracy, a przejście i tak nastąpi po połączeniu.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(1500))
                guard let self, self.connecting, self.hidden else { return }
                self.pendingMove = (0, 0)
                self.unhide()
            }
        }
        Task {
            defer { connecting = false }
            do {
                let session = try await node.openShared(with: target.peer, host: target.host, port: target.port,
                                                        edge: target.layout.edge.opposite, position: position,
                                                        display: target.layout.display)
                capture(session, peerName: target.peer.name)
                if !files.isEmpty { sendDragged(files, session: session, target: target) }
            } catch {
                if !files.isEmpty { DropCatcher.shared.hide() }
                unhide()
                cooldownUntil = Date().addingTimeInterval(3)
                onError?(error.localizedDescription)
            }
        }
    }

    private func capture(_ session: SharedInput, peerName: String) {
        self.session = session
        activePeer = peerName
        // Kursor stoi w miejscu i znika; ruchy dalej przychodzą jako przesunięcia.
        if !hidden {
            CGAssociateMouseAndMouseCursorPosition(0)
            CGDisplayHideCursor(CGMainDisplayID())
            parked = CGEvent(source: nil)?.location
        }
        hidden = false
        // Jedna kolejka: kolejność zachowana, ruchy łączone, gdy sieć nie nadąża (bez narastającego opóźnienia).
        pump = InputPump { try await session.send($0) }
        // Ruch z czasu łączenia idzie pierwszy — szybki ruch przez krawędź nie ginie.
        if pendingMove.dx != 0 || pendingMove.dy != 0 { pump?.push(.relative(dx: pendingMove.dx, dy: pendingMove.dy)) }
        pendingMove = (0, 0)
        // Mysz stojąca na drugim komputerze dłużej niż 2 min nie może zakończyć sesji (kursor wracał sam).
        keepAlive = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(SharedInput.keepAliveInterval))
                guard !Task.isCancelled else { return }
                try? await session.keepAlive()
            }
        }
        Task {
            let position = await session.waitForLeave()
            release(at: position)
        }
        onChange?(peerName)
    }

    private func hide(at point: CGPoint) {
        CGAssociateMouseAndMouseCursorPosition(0)
        CGDisplayHideCursor(CGMainDisplayID())
        parked = point
        hidden = true
    }

    /// Połączenie się nie udało — kursor wraca do zwykłej pracy.
    private func unhide() {
        guard hidden else { return }
        hidden = false
        parked = nil
        CGAssociateMouseAndMouseCursorPosition(1)
        CGDisplayShowCursor(CGMainDisplayID())
    }

    /// Ruch o 1 pt w głąb ekranu i z powrotem — przeciąganie zauważa łapacz pod kursorem.
    private func wiggle(at point: CGPoint, edge: ScreenEdge) {
        let inward: CGPoint = switch edge {
        case .right: CGPoint(x: point.x - 1, y: point.y)
        case .left: CGPoint(x: point.x + 1, y: point.y)
        case .top: CGPoint(x: point.x, y: point.y + 1)
        case .bottom: CGPoint(x: point.x, y: point.y - 1)
        }
        for location in [inward, point] {
            let event = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: location, mouseButton: .left)
            event?.setIntegerValueField(.eventSourceUserData, value: Self.marker)
            event?.post(tap: .cgSessionEventTap)
        }
    }

    /// Pliki przeciągnięte przez krawędź: druga strona (z `kvm-drag`) upuści je pod kursorem, starsza — do Pobranych.
    private func sendDragged(_ files: [URL], session: SharedInput, target: (peer: PairedPeer, host: String, port: UInt16, layout: KvmLayout)) {
        catching = true
        guard let node else { return }
        let batch = UUID().uuidString.lowercased()
        let canDrag = session.canDrag
        Task {
            if canDrag { try? await session.sendDrag(batch: batch, names: files.map(\.lastPathComponent)) }
            do {
                try await node.sendFiles(files, to: target.peer, host: target.host, port: target.port, dragBatch: canDrag ? batch : nil)
            } catch {
                onError?(error.localizedDescription)
            }
        }
    }

    /// Oddaje kursor temu Macowi (przy krawędzi, w miejscu `position`).
    private func release(at position: Double?) {
        guard activePeer != nil else { return }
        if catching {
            catching = false
            DropCatcher.shared.hide(after: 0.3)
        }
        pump?.finish()
        pump = nil
        keepAlive?.cancel()
        keepAlive = nil
        session?.close()
        session = nil
        activePeer = nil
        parked = nil
        CGAssociateMouseAndMouseCursorPosition(1)
        CGDisplayShowCursor(CGMainDisplayID())
        let back = layout ?? KvmLayout.whole(Box(Self.desktop), edge: .right)
        let entry = back.entry(position: position ?? 0.5, inset: 40)
        let point = CGPoint(x: entry.x, y: entry.y)
        CGWarpMouseCursorPosition(point)
        cooldownUntil = Date().addingTimeInterval(0.6)
        onChange?(nil)
    }

    private func forward(_ type: CGEventType, _ event: CGEvent) {
        let send: (InputEvent) -> Void = { [weak self] in self?.pump?.push($0) }
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            send(.relative(dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY)))
            // Kursor Maca ruszył się mimo odczepienia (macOS czasem je cofa, np. przy zmianie aplikacji) — z powrotem na miejsce.
            if let parked, abs(event.location.x - parked.x) > 2 || abs(event.location.y - parked.y) > 2 {
                CGWarpMouseCursorPosition(parked)
                CGAssociateMouseAndMouseCursorPosition(0) // po przeniesieniu: znów odczepione (i bez przerwy po przeniesieniu)
            }
        case .leftMouseDown: send(.button(0, down: true))
        case .leftMouseUp: send(.button(0, down: false))
        case .rightMouseDown: send(.button(1, down: true))
        case .rightMouseUp: send(.button(1, down: false))
        case .otherMouseDown: send(.button(2, down: true))
        case .otherMouseUp: send(.button(2, down: false))
        case .scrollWheel:
            // Gładzik / Magic Mouse: dokładne punkty (~10 pt na linię) zamiast zaokrąglonych linii — płynne przewijanie.
            let continuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            let dy = continuous ? event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1) / 10
                : event.getDoubleValueField(.scrollWheelEventDeltaAxis1)
            let dx = continuous ? event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2) / 10
                : event.getDoubleValueField(.scrollWheelEventDeltaAxis2)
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
