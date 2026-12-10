import AppKit
import SwiftUI

/// Okno z ekranem drugiego komputera; przy sterowaniu mysz i klawiatura w oknie idą do niego.
@MainActor
enum ScreenViewerWindow {
    private static var windows: [NSWindow] = []

    static func show(_ screen: RemoteScreen, title: String) {
        let view = ScreenView(screen: screen)
        let aspect = screen.height > 0 ? Double(screen.width) / Double(screen.height) : 16 / 9
        let width = min(1280, (NSScreen.main?.visibleFrame.width ?? 1440) * 0.8)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: width / aspect),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = screen.control ? String(localized: "\(title) — sterowanie") : String(localized: "\(title) — podgląd")
        window.contentAspectRatio = NSSize(width: aspect, height: 1)
        window.contentView = view
        window.isReleasedWhenClosed = false
        window.center()
        window.makeFirstResponder(view)
        windows.append(window)
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated {
                screen.close()
                windows.removeAll { $0 === window }
            }
        }
        _ = observer
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        Task {
            try? await screen.receiveFrames { frame in
                let image = NSImage(data: frame.jpeg)
                await MainActor.run { view.image = image }
            }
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
    var image: NSImage? { didSet { needsDisplay = true } }
    var disconnected = false
    private var tracking: NSTrackingArea?
    private var heldModifiers: Set<String> = []

    init(screen: RemoteScreen) {
        self.screen = screen
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        image?.draw(in: bounds)
        if disconnected || image == nil {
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
        guard screen.control else { return }
        let screen = screen
        Task { await screen.send(event) }
    }

    private func position(_ event: NSEvent) -> InputEvent {
        let point = convert(event.locationInWindow, from: nil)
        return .move(x: Double(point.x / max(bounds.width, 1)), y: Double(point.y / max(bounds.height, 1)))
    }

    override func mouseMoved(with event: NSEvent) { send(position(event)) }
    override func mouseDragged(with event: NSEvent) { send(position(event)) }
    override func rightMouseDragged(with event: NSEvent) { send(position(event)) }
    override func otherMouseDragged(with event: NSEvent) { send(position(event)) }
    override func mouseDown(with event: NSEvent) { send(position(event)); send(.button(0, down: true)) }
    override func mouseUp(with event: NSEvent) { send(position(event)); send(.button(0, down: false)) }
    override func rightMouseDown(with event: NSEvent) { send(position(event)); send(.button(1, down: true)) }
    override func rightMouseUp(with event: NSEvent) { send(.button(1, down: false)) }
    override func otherMouseDown(with event: NSEvent) { send(position(event)); send(.button(2, down: true)) }
    override func otherMouseUp(with event: NSEvent) { send(.button(2, down: false)) }

    override func scrollWheel(with event: NSEvent) {
        // Gładkie przewijanie gładzika: punkty → linie (~10 pt na linię).
        let factor = event.hasPreciseScrollingDeltas ? 0.1 : 1
        let dy = -event.scrollingDeltaY * factor, dx = -event.scrollingDeltaX * factor
        if abs(dx) >= 0.5 || abs(dy) >= 0.5 { send(.scroll(dx: dx.rounded(), dy: dy.rounded())) }
    }

    override func keyDown(with event: NSEvent) {
        if let code = KeyMap.codeByMac[Int(event.keyCode)] { send(.key(code: code, down: true)) }
    }

    override func keyUp(with event: NSEvent) {
        if let code = KeyMap.codeByMac[Int(event.keyCode)] { send(.key(code: code, down: false)) }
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
