import AppKit
import QuartzCore

/// Krótki pierścień wokół kursora po przejściu wspólnej myszy — od razu widać, na którym ekranie jest kursor.
@MainActor
enum CursorRing {
    /// Wyłączane w ustawieniach (czytane z różnych wątków — zwykła wartość pod blokadą).
    nonisolated static var isEnabled: Bool {
        get { lock.withLock { enabled } }
        set { lock.withLock { enabled = newValue } }
    }
    private nonisolated(unsafe) static var enabled = true
    private nonisolated static let lock = NSLock()

    private static var panel: NSPanel?
    private static var hideWork: DispatchWorkItem?

    /// Z dowolnego wątku; `point` we współrzędnych CG (z lewego górnego rogu ekranu głównego).
    nonisolated static func flash(at point: CGPoint) {
        guard isEnabled else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { show(at: point) } }
    }

    private static func show(at point: CGPoint) {
        let size: CGFloat = 120
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        let frame = NSRect(x: point.x - size / 2, y: mainHeight - point.y - size / 2, width: size, height: size)
        let panel = panel ?? makePanel()
        self.panel = panel
        panel.setFrame(frame, display: false)
        let ring = CAShapeLayer()
        let bounds = CGRect(origin: .zero, size: frame.size)
        ring.frame = bounds
        ring.path = CGPath(ellipseIn: bounds.insetBy(dx: 8, dy: 8), transform: nil)
        ring.fillColor = nil
        ring.strokeColor = NSColor.controlAccentColor.cgColor
        ring.lineWidth = 4
        ring.opacity = 0
        panel.contentView?.layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
        panel.contentView?.layer?.addSublayer(ring)
        panel.orderFrontRegardless()

        let duration = 0.6
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 0]
        fade.keyTimes = [0, 0.15, 1]
        var animations: [CAAnimation] = [fade]
        // Ograniczenie ruchu: sam błysk, bez kurczenia się pierścienia.
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1.4
            scale.toValue = 0.35
            animations.append(scale)
        }
        let group = CAAnimationGroup()
        group.animations = animations
        group.duration = duration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(group, forKey: "flash")

        hideWork?.cancel()
        let work = DispatchWorkItem { panel.orderOut(nil) }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        let view = NSView()
        view.wantsLayer = true
        panel.contentView = view
        return panel
    }
}
