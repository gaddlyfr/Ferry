import AppKit

/// Nadawca przeciągania przez krawędź (PROTOCOL 7.5): prawie niewidoczne okienko pod zamrożonym kursorem przy krawędzi.
/// Puszczenie przycisku trafia w nie (pliki „upadają” tutaj i nic się z nimi nie dzieje), zamiast w okno pod spodem —
/// inaczej Finder upuściłby pliki w przypadkowe miejsce.
@MainActor
final class DropCatcher {
    static let shared = DropCatcher()

    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    var isShown: Bool { panel != nil }

    /// `point` we współrzędnych CG (z lewego górnego rogu ekranu głównego).
    func show(at point: CGPoint) {
        hideWork?.cancel()
        let size: CGFloat = 80
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        let frame = NSRect(x: point.x - size / 2, y: mainHeight - point.y - size / 2, width: size, height: size)
        if let panel {
            panel.setFrame(frame, display: false)
            return
        }
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = NSColor(white: 1, alpha: 0.02)
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = CatcherView(frame: NSRect(origin: .zero, size: frame.size))
        panel.orderFrontRegardless()
        self.panel = panel
    }

    /// Chowa okienko po chwili (puszczenie musi najpierw trafić w nie).
    func hide(after delay: TimeInterval = 0) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.panel?.orderOut(nil)
            self?.panel = nil
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Pliki przeciągane teraz (np. z Findera); puste, gdy nic się nie przeciąga.
    static func draggedFiles(since changeCount: Int) -> [URL] {
        let pasteboard = NSPasteboard(name: .drag)
        guard pasteboard.changeCount != changeCount else { return [] }
        return (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
}

private final class CatcherView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }
    // Nic nie kopiujemy — pliki idą przez sieć na drugi komputer.
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { true }
}
