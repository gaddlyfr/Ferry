import AppKit
import CoreVideo
import ImageIO
import SwiftUI

/// Okno z ekranem drugiego komputera; przy sterowaniu mysz i klawiatura w oknie idą do niego.
@MainActor
enum ScreenViewerWindow {
    private static var windows: [NSWindow] = []
    private static var peers: [ObjectIdentifier: String] = [:]

    /// Rozłączenie z komputerem zamyka jego podglądy.
    static func close(peerID: String) {
        for window in windows where peers[ObjectIdentifier(window)] == peerID { window.close() }
    }

    /// Ostatnio wybrane ustawienia podglądu (zapamiętywane).
    static var savedSettings: ScreenSettings {
        get {
            guard let data = UserDefaults.standard.data(forKey: "screenSettings"),
                  let settings = try? JSONDecoder().decode(ScreenSettings.self, from: data) else { return ScreenSettings() }
            return settings.clamped
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "screenSettings") }
    }

    static func show(_ screen: RemoteScreen, title: String, peerID: String? = nil) {
        let view = ScreenView(screen: screen)
        let controls = ScreenControls(screen: screen)
        let aspect = screen.height > 0 ? Double(screen.width) / Double(screen.height) : 16 / 9
        let width = min(1280, (NSScreen.main?.visibleFrame.width ?? 1440) * 0.8)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: width / aspect),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = screen.control ? String(localized: "\(title) — sterowanie") : String(localized: "\(title) — podgląd")
        window.contentAspectRatio = NSSize(width: aspect, height: 1)
        window.contentView = view
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = controls
        accessory.layoutAttribute = .trailing
        window.addTitlebarAccessoryViewController(accessory)
        controls.onSizeChange = { [weak window] width, height in
            guard let window else { return }
            let aspect = Double(width) / Double(height)
            guard abs(aspect - window.contentAspectRatio.width / max(window.contentAspectRatio.height, 1)) > 0.01 else { return }
            window.contentAspectRatio = NSSize(width: aspect, height: 1)
            var frame = window.frame
            let content = window.contentRect(forFrameRect: frame)
            let newHeight = content.width / aspect
            frame.origin.y += content.height - newHeight
            frame.size.height += newHeight - content.height
            window.setFrame(frame, display: true, animate: true)
        }
        window.isReleasedWhenClosed = false
        window.center()
        window.makeFirstResponder(view)
        windows.append(window)
        if let peerID { peers[ObjectIdentifier(window)] = peerID }
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated {
                screen.close()
                peers[ObjectIdentifier(window)] = nil
                windows.removeAll { $0 === window }
            }
        }
        _ = observer
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        let decoder = FrameDecoder(requestKeyframe: { await screen.requestKeyframe() }) { image, frame in
            view.show(image)
            controls.frameArrived(width: frame.width, height: frame.height, codec: frame.codec)
        }
        Task {
            try? await screen.receiveFrames { frame in await decoder.submit(frame) }
            await MainActor.run {
                view.disconnected = true
                view.needsDisplay = true
            }
        }
    }
}

/// Widok klatek + przechwytywanie myszy i klawiatury (gdy sterowanie dozwolone).
final class ScreenView: NSView {
    let screen: RemoteScreen
    private var hasImage = false
    var disconnected = false

    /// Klatka na warstwie (bez rysowania w draw — szybciej; H.264 prosto z IOSurface dekodera).
    func show(_ image: FrameImage) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = image.layerContents
        CATransaction.commit()
        if !hasImage {
            hasImage = true
            needsDisplay = true
        }
    }
    private var tracking: NSTrackingArea?
    private var heldModifiers: Set<String> = []
    /// Wciśnięte zwykłe klawisze i przyciski — puszczane, gdy okno traci fokus (inaczej zostawały wciśnięte po drugiej stronie).
    private var heldKeys: Set<String> = []
    private var heldButtons: Set<Int> = []
    private var resignObserver: NSObjectProtocol?

    init(screen: RemoteScreen) {
        self.screen = screen
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resize
        layerContentsRedrawPolicy = .never
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        if disconnected || !hasImage {
            NSColor.black.setFill()
            bounds.fill()
            let text = disconnected ? String(localized: "Połączenie zakończone") : String(localized: "Łączenie…")
            let attributes: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.systemFont(ofSize: 15)]
            let size = text.size(withAttributes: attributes)
            text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attributes)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    private func send(_ event: InputEvent) {
        screen.post(event)
    }

    private func position(_ event: NSEvent) -> InputEvent {
        let point = convert(event.locationInWindow, from: nil)
        return .move(x: Double(point.x / max(bounds.width, 1)), y: Double(point.y / max(bounds.height, 1)))
    }

    override func mouseMoved(with event: NSEvent) { send(position(event)) }
    override func mouseDragged(with event: NSEvent) { send(position(event)) }
    override func rightMouseDragged(with event: NSEvent) { send(position(event)) }
    override func otherMouseDragged(with event: NSEvent) { send(position(event)) }
    override func mouseDown(with event: NSEvent) { press(0, event) }
    override func mouseUp(with event: NSEvent) { release(0, event) }
    override func rightMouseDown(with event: NSEvent) { press(1, event) }
    override func rightMouseUp(with event: NSEvent) { release(1, event) }
    override func otherMouseDown(with event: NSEvent) { if let b = Self.otherButton(event) { press(b, event) } }
    override func otherMouseUp(with event: NSEvent) { if let b = Self.otherButton(event) { release(b, event) } }

    /// Środkowy (2) albo boczne wstecz / dalej (3, 4); dalsze przyciski pomijane.
    private static func otherButton(_ event: NSEvent) -> Int? { (2...4).contains(event.buttonNumber) ? event.buttonNumber : nil }

    private func press(_ button: Int, _ event: NSEvent) {
        send(position(event))
        heldButtons.insert(button)
        send(.button(button, down: true))
    }

    private func release(_ button: Int, _ event: NSEvent) {
        send(position(event))
        heldButtons.remove(button)
        send(.button(button, down: false))
    }

    override func scrollWheel(with event: NSEvent) {
        // Gładkie przewijanie gładzika: punkty → ułamki linii (~10 pt na linię); druga strona sumuje ułamki.
        let factor = event.hasPreciseScrollingDeltas ? 0.1 : 1
        let dy = -event.scrollingDeltaY * factor, dx = -event.scrollingDeltaX * factor
        if dx != 0 || dy != 0 { send(.scroll(dx: dx, dy: dy)) }
    }

    override func keyDown(with event: NSEvent) {
        guard let code = KeyMap.codeByMac[Int(event.keyCode)] else { return }
        heldKeys.insert(code)
        send(.key(code: code, down: true))
    }

    override func keyUp(with event: NSEvent) {
        guard let code = KeyMap.codeByMac[Int(event.keyCode)] else { return }
        heldKeys.remove(code)
        send(.key(code: code, down: false))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        guard let window else { return }
        resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseHeld() }
        }
    }

    /// Okno straciło fokus (⌘Tab, klik obok): puszczenia trafiłyby do innego okna — wysyłamy je sami.
    private func releaseHeld() {
        for button in heldButtons { send(.button(button, down: false)) }
        for code in heldKeys.union(heldModifiers) { send(.key(code: code, down: false)) }
        heldButtons = []
        heldKeys = []
        heldModifiers = []
    }

    override func flagsChanged(with event: NSEvent) {
        guard let code = KeyMap.codeByMac[Int(event.keyCode)] else { return }
        let down = !heldModifiers.contains(code)
        if down { heldModifiers.insert(code) } else { heldModifiers.remove(code) }
        send(.key(code: code, down: down))
    }

    /// ⌘Q, ⌘W itd. trafiają do drugiego komputera, a nie zamykają okna (gdy sterujemy).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard screen.control else { return false }
        keyDown(with: event)
        return true
    }
}

/// Rozdzielczość, klatki na sekundę i jakość podglądu + licznik rzeczywistych FPS (pasek tytułu okna).
@MainActor
final class ScreenControls: NSStackView {
    private let screen: RemoteScreen
    private let resolution = NSPopUpButton()
    private let fps = NSPopUpButton()
    private let quality = NSPopUpButton()
    /// Ekran drugiego komputera (PROTOCOL 7.3) — tylko gdy ma ich kilka.
    private let display = NSPopUpButton()
    private let meter = NSTextField(labelWithString: "")
    private var frames: [Date] = []
    private var size = ""
    private var lastSize = (0, 0)
    /// Nowy rozmiar obrazu (np. inny ekran) — okno dopasowuje proporcje.
    var onSizeChange: ((Int, Int) -> Void)?

    static let widths: [(String, Int)] = [("720p", 1280), ("1080p", 1920), ("1440p", 2560), (String(localized: "Pełna"), 3840)]
    static let rates = [10, 15, 30, 60]
    static let qualities: [(String, Double)] = [(String(localized: "Niska"), 0.4), (String(localized: "Średnia"), 0.6), (String(localized: "Wysoka"), 0.8)]

    init(screen: RemoteScreen) {
        self.screen = screen
        super.init(frame: NSRect(x: 0, y: 0, width: 420, height: 28))
        orientation = .horizontal
        spacing = 6
        edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 8)
        let saved = ScreenViewerWindow.savedSettings
        for (title, _) in Self.widths { resolution.addItem(withTitle: title) }
        for rate in Self.rates { fps.addItem(withTitle: String(localized: "\(rate) kl./s")) }
        for (title, _) in Self.qualities { quality.addItem(withTitle: title) }
        resolution.selectItem(at: Self.widths.firstIndex { $0.1 >= saved.maxWidth } ?? 1)
        fps.selectItem(at: Self.rates.firstIndex { $0 >= saved.fps } ?? 2)
        quality.selectItem(at: Self.qualities.firstIndex { $0.1 >= saved.quality - 0.01 } ?? 1)
        for popup in [resolution, fps, quality] {
            popup.controlSize = .small
            popup.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            popup.target = self
            popup.action = #selector(changed)
            popup.isEnabled = screen.canConfigure
            if !screen.canConfigure { popup.toolTip = String(localized: "Drugi komputer ma starszą wersję Ferry — zaktualizuj go.") }
        }
        for item in screen.displays {
            display.addItem(withTitle: item.main ? String(localized: "\(item.name) (główny)") : item.name)
            display.lastItem?.tag = item.id
        }
        display.selectItem(withTag: screen.display)
        display.controlSize = .small
        display.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        display.target = self
        display.action = #selector(changed)
        display.toolTip = String(localized: "Ekran")
        display.isHidden = screen.displays.count < 2
        resolution.toolTip = resolution.toolTip ?? String(localized: "Rozdzielczość")
        fps.toolTip = fps.toolTip ?? String(localized: "Klatki na sekundę")
        quality.toolTip = quality.toolTip ?? String(localized: "Jakość obrazu")
        meter.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        meter.textColor = .secondaryLabelColor
        for view in [meter, display, resolution, fps, quality] { addArrangedSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    var settings: ScreenSettings {
        ScreenSettings(maxWidth: Self.widths[max(resolution.indexOfSelectedItem, 0)].1, fps: Self.rates[max(fps.indexOfSelectedItem, 0)],
                       quality: Self.qualities[max(quality.indexOfSelectedItem, 0)].1,
                       display: screen.displays.count > 1 ? max(display.selectedTag(), 0) : 0)
    }

    @objc private func changed() {
        let settings = settings
        ScreenViewerWindow.savedSettings = settings
        let screen = screen
        Task { await screen.configure(settings) }
    }

    /// Licznik: klatki z ostatniej sekundy i rozmiar obrazu.
    func frameArrived(width: Int, height: Int, codec: ScreenCodec) {
        let now = Date()
        frames.append(now)
        frames.removeAll { now.timeIntervalSince($0) > 1 }
        size = "\(width)×\(height)"
        if lastSize != (width, height), width > 0, height > 0 {
            lastSize = (width, height)
            onSizeChange?(width, height)
        }
        meter.stringValue = "\(frames.count) kl./s · \(size) · \(codec == .h264 ? "H.264" : "JPEG")"
    }
}

/// Dekodowanie w tle. JPEG: przy zaległościach tylko najnowsza klatka. H.264: każda klatka po kolei (klatki P zależą od
/// poprzednich), pokazywana ostatnia zdekodowana; po błędzie — prośba o klatkę kluczową i czekanie na nią.
actor FrameDecoder {
    private let display: @MainActor (FrameImage, ScreenFrame) -> Void
    private let requestKeyframe: @Sendable () async -> Void
    private var pending: [ScreenFrame] = []
    private var busy = false
    private let h264 = H264Decoder()
    private var waitingForKey = false

    init(requestKeyframe: @escaping @Sendable () async -> Void = {}, display: @escaping @MainActor (FrameImage, ScreenFrame) -> Void) {
        self.requestKeyframe = requestKeyframe
        self.display = display
    }

    func submit(_ frame: ScreenFrame) {
        if frame.codec == .jpeg { pending.removeAll() }
        pending.append(frame)
        guard !busy else { return }
        busy = true
        Task.detached(priority: .userInitiated) { await self.drain() }
    }

    private func drain() async {
        while !pending.isEmpty {
            let batch = pending
            pending.removeAll()
            var shown: (FrameImage, ScreenFrame)?
            for frame in batch {
                if let image = decode(frame) { shown = (image, frame) }
            }
            if let shown { await MainActor.run { display(shown.0, shown.1) } }
        }
        busy = false
    }

    private func decode(_ frame: ScreenFrame) -> FrameImage? {
        switch frame.codec {
        case .jpeg:
            let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            guard let source = CGImageSourceCreateWithData(frame.jpeg as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, options) else { return nil }
            return .image(image)
        case .h264:
            if waitingForKey, !frame.isKey { return nil }
            guard let buffer = h264.decode(frame.jpeg) else {
                waitingForKey = true
                let request = requestKeyframe
                Task { await request() }
                return nil
            }
            waitingForKey = false
            return .buffer(buffer)
        }
    }
}

/// Zdekodowana klatka: obraz (JPEG) albo bufor IOSurface (H.264, bez kopiowania).
enum FrameImage: @unchecked Sendable {
    case image(CGImage)
    case buffer(CVPixelBuffer)

    var layerContents: Any? {
        switch self {
        case let .image(image): image
        case let .buffer(buffer): CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
        }
    }
}

