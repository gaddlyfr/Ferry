import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Wspólna mysz i klawiatura po stronie sterującej (PROTOCOL 6.5): kursor wyjeżdża za ustawioną krawędź ekranu Maca
/// i steruje drugim komputerem. Wymaga zgody „Dostępność” (przechwytywanie zdarzeń).
///
/// Przechwytywanie (`SharedMouseTap`) działa na własnym wątku: każde zdarzenie myszy w systemie przechodzi przez nie,
/// więc zajęty wątek główny Ferry (okno „Sieć”, długa lista) nie może spowalniać kursora w całym systemie.
/// Tutaj (wątek główny) zostaje tylko to, co rzadkie: łączenie, przejęcie i oddanie kursora.
@MainActor
final class SharedMouseController {
    typealias Target = (peer: PairedPeer, host: String, port: UInt16, layout: KvmLayout)

    /// Komputer o danym id, jeśli jest w sieci: adres + układ ekranów (krawędź monitora i wspólny odcinek).
    var target: (String) -> Target? = { _ in nil }
    /// Układy wszystkich komputerów, na które może wyjechać kursor (każdy przez swoją krawędź).
    var layouts: () -> [(id: String, layout: KvmLayout)] = { [] } {
        didSet { refreshTarget() }
    }
    var node: FerryNode?
    /// Zmiana stanu (do wskaźnika w pasku menu): nazwa sterowanego komputera albo nil.
    var onChange: ((String?) -> Void)?
    var onError: ((String) -> Void)?

    private(set) var activePeer: String?
    private let tap = SharedMouseTap()
    private var session: SharedInput?
    private var keepAlive: Task<Void, Never>?
    /// Układ, przez który kursor wyjechał — tędy wraca.
    private var layout: KvmLayout?
    /// Odświeżanie zapamiętanego celu (urządzenie w sieci, układ ekranów) — wątek przechwytywania czyta tylko kopię.
    private var refresher: Timer?
    private var screenObserver: NSObjectProtocol?
    /// Przeciąganie plików przez krawędź (PROTOCOL 7.5): licznik schowka przeciągania przy wciśnięciu przycisku.
    private var dragChangeCount = NSPasteboard(name: .drag).changeCount

    /// Znacznik naszych własnych zdarzeń (łapacz, zdarzenia od drugiego komputera) — przepuszczane bez zmian
    /// i bez sprawdzania krawędzi (inaczej sterowany Mac „odbijał” kursor z powrotem na drugi komputer).
    nonisolated static let marker: Int64 = 0x4645_5259

    var isRunning: Bool { tap.isRunning }
    var options: SharedMouseTap.Options {
        get { tap.options }
        set { tap.options = newValue }
    }
    /// Kursor zablokowany na tym Macu (⌃⌥L).
    var onLockChange: ((Bool) -> Void)?
    var isLocked: Bool {
        get { tap.withState { $0.locked } }
        set { tap.withState { $0.locked = newValue } }
    }
    /// Ten Mac jest teraz sterowany wspólną myszą drugiego komputera — sam nie przejmuje kursora.
    var suspended: Bool {
        get { tap.withState { $0.suspended } }
        set { tap.withState { $0.suspended = newValue } }
    }
    /// Kursor u drugiego komputera albo w drodze — wtedy nie przyjmujemy jego wspólnej myszy (`kvm-busy`).
    var isBusy: Bool { activePeer != nil || tap.withState { $0.active || $0.connecting } }

    init() {
        tap.onEdge = { [weak self] crossing in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.beginCrossing(crossing) } }
        }
        tap.onLeftDown = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.dragChangeCount = NSPasteboard(name: .drag).changeCount } }
        }
        tap.onEscape = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.release(at: nil) } }
        }
        tap.onLockChange = { [weak self] locked in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.onLockChange?(locked) } }
        }
        tap.onCatchEnd = {
            DispatchQueue.main.async { MainActor.assumeIsolated { DropCatcher.shared.hide(after: 0.3) } }
        }
    }

    /// Włącza nasłuch krawędzi (pasywny, zdarzenia przechodzą dalej). Zwraca false bez zgody „Dostępność”.
    @discardableResult
    func start() -> Bool {
        guard !tap.isRunning else { return true }
        guard AXIsProcessTrusted(), tap.start() else { return false }
        refreshTarget()
        let refresher = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshTarget() }
        }
        refresher.tolerance = 0.3
        RunLoop.main.add(refresher, forMode: .common)
        self.refresher = refresher
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshTarget() }
        }
        return true
    }

    func stop() {
        release(at: nil)
        tap.abortCrossing(cooldown: 0)
        refresher?.invalidate()
        refresher = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        tap.stop()
    }

    /// Blokada ekranu albo uśpienie: kursor wraca do tego Maca, łączenie w toku przerwane.
    func releaseForLock() {
        release(at: nil)
        tap.abortCrossing(cooldown: 2)
    }

    /// Kopia układu dla wątku przechwytywania (nil = nie ma dokąd wyjechać: brak urządzenia albo poza siecią).
    func refreshTarget() {
        let layouts = layouts()
        tap.withState { $0.layouts = layouts }
    }

    /// Wszystkie ekrany razem (bez układu kursor wyjeżdża za krawędź całego pulpitu).
    nonisolated static var desktop: CGRect { monitors.reduce(CGRect.null) { $0.union($1) } }

    /// Monitory we współrzędnych z lewego górnego rogu ekranu głównego (CGDisplayBounds).
    nonisolated static var monitors: [CGRect] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return ids.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }.map(CGDisplayBounds)
    }

    /// Kursor dotknął krawędzi (zgłoszone przez wątek przechwytywania, który już schował kursor, jeśli nie ma przeciągania).
    private func beginCrossing(_ crossing: SharedMouseTap.Crossing) {
        guard let target = target(crossing.peerID), let node else {
            tap.abortCrossing(cooldown: 1)
            return
        }
        layout = crossing.layout
        // Przy krawędzi z wciśniętym przyciskiem i plikami w schowku przeciągania — łapacz pod kursorem.
        let files = crossing.dragging ? DropCatcher.draggedFiles(since: dragChangeCount) : []
        if !files.isEmpty {
            DropCatcher.shared.show(at: crossing.point)
            Self.wiggle(at: crossing.point, edge: crossing.layout.edge)
        }
        Task {
            do {
                let session = try await node.openShared(with: target.peer, host: target.host, port: target.port,
                                                        edge: crossing.layout.edge.opposite, position: crossing.position,
                                                        display: crossing.layout.display)
                capture(session, peerName: target.peer.name)
                if !files.isEmpty {
                    sendDragged(files, session: session, target: target)
                } else if crossing.dragging {
                    tap.releaseLocalLeftButton()
                }
            } catch {
                if !files.isEmpty { DropCatcher.shared.hide() }
                tap.abortCrossing(cooldown: 3)
                onError?(error.localizedDescription)
            }
        }
    }

    private func capture(_ session: SharedInput, peerName: String) {
        self.session = session
        activePeer = peerName
        // Jedna kolejka: kolejność zachowana, ruchy łączone, gdy sieć nie nadąża (bez narastającego opóźnienia).
        let pump = InputPump { try await session.send($0) }
        tap.capture(pump: pump)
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

    /// Ruch o 1 pt w głąb ekranu i z powrotem — przeciąganie zauważa łapacz pod kursorem.
    private static func wiggle(at point: CGPoint, edge: ScreenEdge) {
        let inward: CGPoint = switch edge {
        case .right: CGPoint(x: point.x - 1, y: point.y)
        case .left: CGPoint(x: point.x + 1, y: point.y)
        case .top: CGPoint(x: point.x, y: point.y + 1)
        case .bottom: CGPoint(x: point.x, y: point.y - 1)
        }
        for location in [inward, point] {
            let event = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: location, mouseButton: .left)
            event?.setIntegerValueField(.eventSourceUserData, value: marker)
            event?.post(tap: .cgSessionEventTap)
        }
    }

    /// Pliki przeciągnięte przez krawędź: druga strona (z `kvm-drag`) upuści je pod kursorem, starsza — do Pobranych.
    private func sendDragged(_ files: [URL], session: SharedInput, target: Target) {
        tap.withState { $0.catching = true }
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
        if tap.endCapture() { DropCatcher.shared.hide(after: 0.3) }
        keepAlive?.cancel()
        keepAlive = nil
        session?.close()
        session = nil
        activePeer = nil
        let back = layout ?? KvmLayout.whole(Box(Self.desktop), edge: .right)
        let entry = back.entry(position: position ?? 0.5, inset: 40)
        CGWarpMouseCursorPosition(CGPoint(x: entry.x, y: entry.y))
        CursorRing.flash(at: CGPoint(x: entry.x, y: entry.y))
        onChange?(nil)
    }
}

/// Przechwytywanie zdarzeń wspólnej myszy na osobnym wątku (z własną pętlą zdarzeń). Stan pod blokadą — czyta go
/// i zmienia także wątek główny (`SharedMouseController`). Rzadkie zdarzenia (krawędź, ⌃⌥⎋) idą do wątku głównego.
final class SharedMouseTap: @unchecked Sendable {
    struct State {
        /// Kursor jest u drugiego komputera — zdarzenia idą do `pump`.
        var active = false
        /// Łączenie w toku (kursor dotknął krawędzi).
        var connecting = false
        /// Kursor schowany i odczepiony przy krawędzi, sesja jeszcze się łączy.
        var hidden = false
        /// Łapacz przeciągania czeka na puszczenie przycisku.
        var catching = false
        /// Gdzie stoi schowany kursor — macOS potrafi go znów „przyczepić” do myszy, wtedy wraca tutaj.
        var parked: CGPoint?
        var pump: InputPump?
        /// Ruch zebrany w trakcie łączenia (kursor stoi przy krawędzi, ale delty płyną) — wysyłany na start sesji.
        var pendingMove = (dx: 0.0, dy: 0.0)
        /// Kopia układów (odświeżana przez wątek główny); pusta = nie ma dokąd wyjechać.
        var layouts: [(id: String, layout: KvmLayout)] = []
        var suspended = false
        var cooldownUntil = Date.distantPast
        var options = Options()
        /// Kursor „przyklejony” do tego Maca (⌃⌥L) — nie wyjeżdża przez krawędź.
        var locked = false
        var gate = EdgeGate()
    }

    /// Ustawienia wspólnej myszy (z ustawień Ferry).
    struct Options: Equatable, Sendable {
        /// Mnożnik ruchu na drugim komputerze (inna gęstość ekranu, inna czułość myszy).
        var speed = 1.0
        /// Ile trzeba „docisnąć” kursor do krawędzi (0 = od razu).
        var edgeDelay: TimeInterval = 0
        /// Bez przejścia przy rogach monitora.
        var deadCorners = false
        /// Skróty ⌃⌥K (przełącz na drugi komputer i z powrotem) i ⌃⌥L (zablokuj kursor na tym Macu).
        var hotkeys = true

        static let speedRange = 0.5...3.0
    }

    /// NX_SYSDEFINED — klawisze multimedialne (głośność, odtwarzanie) i jasność.
    static let systemDefined = CGEventType(rawValue: 14)!

    struct Crossing {
        let peerID: String
        let point: CGPoint
        let position: Double
        let dragging: Bool
        let layout: KvmLayout
    }

    var onEdge: (@Sendable (Crossing) -> Void)?
    var onLeftDown: (@Sendable () -> Void)?
    var onEscape: (@Sendable () -> Void)?
    var onCatchEnd: (@Sendable () -> Void)?
    var onLockChange: (@Sendable (Bool) -> Void)?

    private let lock = NSLock()
    private var state = State()
    private var machPort: CFMachPort?
    private var runLoop: CFRunLoop?
    private var thread: Thread?

    var isRunning: Bool { lock.withLock { machPort != nil } }

    func withState<T>(_ body: (inout State) -> T) -> T {
        lock.withLock { body(&state) }
    }

    var options: Options {
        get { withState { $0.options } }
        set {
            withState {
                $0.options = newValue
                $0.gate = EdgeGate(delay: newValue.edgeDelay, cornerMargin: newValue.deadCorners ? EdgeGate.corner : 0)
            }
        }
    }

    /// Tworzy przechwytywanie na nowym wątku; false = brak zgody „Dostępność” (macOS nie dał przechwytywania).
    func start() -> Bool {
        let ready = DispatchSemaphore(value: 0)
        var created = false
        let thread = Thread { [self] in
            let types: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .leftMouseDown, .leftMouseUp,
                                        .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .scrollWheel, .keyDown, .keyUp,
                                        .flagsChanged, Self.systemDefined]
            let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
            let callback: CGEventTapCallBack = { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                return Unmanaged<SharedMouseTap>.fromOpaque(refcon).takeUnretainedValue().handle(type, event)
            }
            guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                               eventsOfInterest: mask, callback: callback,
                                               userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
                ready.signal()
                return
            }
            let source = CFMachPortCreateRunLoopSource(nil, port, 0)
            let loop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(loop, source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            lock.withLock {
                machPort = port
                runLoop = loop
            }
            created = true
            ready.signal()
            CFRunLoopRun()
            CGEvent.tapEnable(tap: port, enable: false)
            CFRunLoopRemoveSource(loop, source, .commonModes)
            CFMachPortInvalidate(port)
        }
        thread.name = "Ferry.SharedMouse"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        if created { self.thread = thread }
        return created
    }

    func stop() {
        let loop: CFRunLoop? = lock.withLock {
            defer {
                machPort = nil
                runLoop = nil
            }
            return runLoop
        }
        if let loop { CFRunLoopStop(loop) }
        thread = nil
    }

    // MARK: Wątek główny

    /// Sesja gotowa: kursor schowany (jeśli jeszcze nie był), zdarzenia idą do `pump`, najpierw ruch z czasu łączenia.
    func capture(pump: InputPump) {
        lock.withLock {
            if !state.hidden {
                CGAssociateMouseAndMouseCursorPosition(0)
                CGDisplayHideCursor(CGMainDisplayID())
                state.parked = CGEvent(source: nil)?.location
            }
            state.hidden = false
            state.connecting = false
            state.active = true
            state.pump = pump
            if state.pendingMove.dx != 0 || state.pendingMove.dy != 0 {
                let speed = state.options.speed
                pump.push(.relative(dx: state.pendingMove.dx * speed, dy: state.pendingMove.dy * speed))
            }
            state.pendingMove = (0, 0)
        }
        handOverModifiers(to: pump)
    }

    /// Modyfikatory przytrzymane w chwili przejścia (np. ⇧ przy zaznaczaniu): ich puszczenie pójdzie już do drugiego
    /// komputera, więc tam je wciskamy, a tutaj puszczamy — inaczej ten Mac myślał, że ⇧/⌘ są wciąż wciśnięte,
    /// a drugi komputer nie wiedział o nich przy pierwszym kliknięciu.
    private func handOverModifiers(to pump: InputPump) {
        let modifiers: [(code: String, key: Int, flag: CGEventFlags)] = [
            ("ShiftLeft", kVK_Shift, .maskShift), ("ShiftRight", kVK_RightShift, .maskShift),
            ("ControlLeft", kVK_Control, .maskControl), ("ControlRight", kVK_RightControl, .maskControl),
            ("AltLeft", kVK_Option, .maskAlternate), ("AltRight", kVK_RightOption, .maskAlternate),
            ("MetaLeft", kVK_Command, .maskCommand), ("MetaRight", kVK_RightCommand, .maskCommand),
        ]
        let held = modifiers.filter { CGEventSource.keyState(.hidSystemState, key: CGKeyCode($0.key)) }
        guard !held.isEmpty else { return }
        var flags = CGEventSource.flagsState(.hidSystemState)
        for modifier in held {
            pump.push(.key(code: modifier.code, down: true))
            flags.remove(modifier.flag)
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(modifier.key), keyDown: false)
            event?.type = .flagsChanged
            event?.flags = flags
            event?.setIntegerValueField(.eventSourceUserData, value: SharedMouseController.marker)
            event?.post(tap: .cgSessionEventTap)
        }
    }

    /// Lewy przycisk przytrzymany przy przejściu bez plików (np. przeciągane okno albo zaznaczanie): jego puszczenie
    /// pójdzie do drugiego komputera — tutaj puszczamy go od razu, żeby przeciąganie nie zostało „zawieszone”.
    func releaseLocalLeftButton() {
        guard CGEventSource.buttonState(.hidSystemState, button: .left) else { return }
        let point = lock.withLock { state.parked } ?? CGEvent(source: nil)?.location ?? .zero
        let event = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
        event?.setIntegerValueField(.eventSourceUserData, value: SharedMouseController.marker)
        event?.post(tap: .cgSessionEventTap)
    }

    /// Koniec sterowania: kursor wraca do pracy. Zwraca true, jeśli czekał łapacz przeciągania (do schowania).
    func endCapture() -> Bool {
        lock.withLock {
            guard state.active else { return false }
            let catching = state.catching
            state.active = false
            state.catching = false
            state.pump?.finish()
            state.pump = nil
            state.parked = nil
            state.cooldownUntil = Date().addingTimeInterval(0.6)
            CGAssociateMouseAndMouseCursorPosition(1)
            CGDisplayShowCursor(CGMainDisplayID())
            return catching
        }
    }

    /// Łączenie się nie udało (albo nie ma już celu) — kursor wraca do zwykłej pracy.
    func abortCrossing(cooldown: TimeInterval) {
        lock.withLock {
            guard state.connecting else { return }
            state.connecting = false
            state.pendingMove = (0, 0)
            state.cooldownUntil = Date().addingTimeInterval(cooldown)
            unhideLocked()
        }
    }

    // MARK: Wątek przechwytywania

    private func unhideLocked() {
        guard state.hidden else { return }
        state.hidden = false
        state.parked = nil
        CGAssociateMouseAndMouseCursorPosition(1)
        CGDisplayShowCursor(CGMainDisplayID())
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port = lock.withLock({ machPort }) { CGEvent.tapEnable(tap: port, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == SharedMouseController.marker { return Unmanaged.passUnretained(event) }
        lock.lock()
        guard state.active, let pump = state.pump else {
            if type == Self.systemDefined {
                lock.unlock()
                return Unmanaged.passUnretained(event)
            }
            let result = handleIdle(type, event)
            lock.unlock()
            return result
        }
        // Puszczenie przycisku przy przeciąganiu plików: także tutaj, żeby trafiło w łapacz (Finder kończy przeciąganie).
        let endCatch = type == .leftMouseUp && state.catching
        if endCatch { state.catching = false }
        let parked = state.parked
        let options = state.options
        lock.unlock()
        if type == Self.systemDefined {
            // Klawisze multimedialne do drugiego komputera; jasność i inne zdarzenia systemowe zostają tutaj.
            guard let code = Self.mediaCode(event) else { return Unmanaged.passUnretained(event) }
            pump.push(.key(code: code.code, down: code.down))
            return nil
        }
        forward(type, event, pump: pump, parked: parked, options: options)
        if endCatch {
            onCatchEnd?()
            return Unmanaged.passUnretained(event)
        }
        return nil // przechwycone — ten Mac ich nie dostaje
    }

    /// Kursor u nas (pod blokadą): pilnujemy krawędzi, w trakcie łączenia zbieramy ruch.
    private func handleIdle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .leftMouseDown { onLeftDown?() }
        let moving = type == .mouseMoved || type == .leftMouseDragged
        // Ruch zbierany tylko, gdy kursor jest już schowany (po powrocie kursora do pracy ruch należy do tego Maca).
        if state.connecting, state.hidden, moving {
            state.pendingMove.dx += event.getDoubleValueField(.mouseEventDeltaX)
            state.pendingMove.dy += event.getDoubleValueField(.mouseEventDeltaY)
        }
        // Łączenie w toku z już schowanym kursorem: mysz należy do drugiego komputera (ruch zebrany wyżej), klawiatura jeszcze tutaj.
        if state.hidden, ![.keyDown, .keyUp, .flagsChanged].contains(type) { return nil }
        if moving { checkEdge(event.location, dragging: type == .leftMouseDragged) }
        if (type == .keyDown || type == .keyUp), state.options.hotkeys, handleHotkey(event, down: type == .keyDown) { return nil }
        return Unmanaged.passUnretained(event)
    }

    /// ⌃⌥K — kursor na drugi komputer (na środek wspólnej krawędzi) bez ruszania myszą; ⌃⌥L — blokada kursora na tym Macu.
    /// true = skrót obsłużony (zdarzenie nie trafia do aplikacji).
    private func handleHotkey(_ event: CGEvent, down: Bool) -> Bool {
        let flags = event.flags
        guard flags.contains(.maskControl), flags.contains(.maskAlternate), !flags.contains(.maskCommand) else { return false }
        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        switch keyCode {
        case kVK_ANSI_L:
            guard down, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return true }
            state.locked.toggle()
            onLockChange?(state.locked)
            return true
        case kVK_ANSI_K:
            guard down, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return true }
            guard !state.suspended, !state.connecting, let (peerID, layout) = state.layouts.first else { return true }
            let (start, end) = layout.segment
            let middle = (start + end) / 2
            let point: (x: Int, y: Int) = switch layout.edge {
            case .right: (layout.monitor.right - 1, middle)
            case .left: (layout.monitor.x, middle)
            case .top: (middle, layout.monitor.y)
            case .bottom: (middle, layout.monitor.bottom - 1)
            }
            guard let position = layout.exit(x: point.x, y: point.y) else { return true }
            if state.locked {
                state.locked = false
                onLockChange?(false)
            }
            beginCrossing(peerID, at: CGPoint(x: point.x, y: point.y), position: position, dragging: false, layout: layout)
            return true
        default:
            return false
        }
    }

    /// Najpierw tania geometria (to wołane przy każdym ruchu myszy), dopiero przy krawędzi — zgłoszenie do wątku głównego.
    private func checkEdge(_ point: CGPoint, dragging: Bool) {
        guard !state.suspended, !state.connecting, !state.locked, !state.layouts.isEmpty, Date() > state.cooldownUntil else { return }
        let x = Int(point.x.rounded(.down)), y = Int(point.y.rounded(.down))
        // Pierwszy komputer, przez którego krawędź właśnie wyjeżdża kursor (kilka komputerów = kilka krawędzi).
        guard let (peerID, layout, position) = state.layouts.lazy.compactMap({ item in
            item.layout.exit(x: x, y: y).map { (item.id, item.layout, $0) }
        }).first else {
            state.gate.reset()
            return
        }
        guard state.gate.allows(layout, x: x, y: y) else { return }
        beginCrossing(peerID, at: point, position: position, dragging: dragging, layout: layout)
    }

    /// Start przejścia (pod blokadą): kursor znika przy krawędzi, wątek główny łączy się z drugim komputerem.
    private func beginCrossing(_ peerID: String, at point: CGPoint, position: Double, dragging: Bool, layout: KvmLayout) {
        state.connecting = true
        state.pendingMove = (0, 0)
        // Bez przeciągania kursor znika od razu (jak na Windows), a nie dopiero po połączeniu — przejście bez zatrzymania przy krawędzi.
        if !dragging {
            CGAssociateMouseAndMouseCursorPosition(0)
            CGDisplayHideCursor(CGMainDisplayID())
            state.parked = point
            state.hidden = true
            // Wolne łączenie (słabe Wi-Fi, kilka adresów do sprawdzenia): mysz nie może być „zamrożona” — po chwili kursor
            // wraca do pracy, a przejście i tak nastąpi po połączeniu. Bez wątku głównego (może być zajęty).
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                self.lock.withLock {
                    guard self.state.connecting, self.state.hidden else { return }
                    self.state.pendingMove = (0, 0)
                    self.unhideLocked()
                }
            }
        }
        onEdge?(Crossing(peerID: peerID, point: point, position: position, dragging: dragging, layout: layout))
    }

    /// Klawisz multimedialny z NX_SYSDEFINED (podtyp 8): kod W3C i wciśnięcie; nil = inne zdarzenie systemowe.
    private static func mediaCode(_ event: CGEvent) -> (code: String, down: Bool)? {
        guard let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else { return nil }
        let key = (ns.data1 & 0xFFFF_0000) >> 16
        let state = (ns.data1 & 0xFF00) >> 8
        guard let code = KeyMap.codeByMedia[key], state == 0xA || state == 0xB else { return nil }
        return (code, state == 0xA)
    }

    private func forward(_ type: CGEventType, _ event: CGEvent, pump: InputPump, parked: CGPoint?, options: Options) {
        let send: (InputEvent) -> Void = { pump.push($0) }
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            send(.relative(dx: event.getDoubleValueField(.mouseEventDeltaX) * options.speed,
                           dy: event.getDoubleValueField(.mouseEventDeltaY) * options.speed))
            // Kursor Maca ruszył się mimo odczepienia (macOS czasem je cofa, np. przy zmianie aplikacji) — z powrotem na miejsce.
            if let parked, abs(event.location.x - parked.x) > 2 || abs(event.location.y - parked.y) > 2 {
                CGWarpMouseCursorPosition(parked)
                CGAssociateMouseAndMouseCursorPosition(0) // po przeniesieniu: znów odczepione (i bez przerwy po przeniesieniu)
            }
        case .leftMouseDown: send(.button(0, down: true))
        case .leftMouseUp: send(.button(0, down: false))
        case .rightMouseDown: send(.button(1, down: true))
        case .rightMouseUp: send(.button(1, down: false))
        case .otherMouseDown, .otherMouseUp:
            // Środkowy = 2, boczne wstecz / dalej = 3 i 4 (wcześniej wszystkie szły jako środkowy — „wstecz” zamykał kartę).
            let number = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            if (2...4).contains(number) { send(.button(number, down: type == .otherMouseDown)) }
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
            let controlOption = event.flags.contains(.maskControl) && event.flags.contains(.maskAlternate)
            // Awaryjny powrót: ⌃⌥⎋; ze skrótami także ⌃⌥K (przełącz z powrotem).
            if controlOption, keyCode == kVK_Escape || (options.hotkeys && keyCode == kVK_ANSI_K) {
                if type == .keyDown { onEscape?() }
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
