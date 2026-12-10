import AppKit

/// Odbiorca przeciągania przez krawędź (PROTOCOL 7.5): pliki dotarły, przycisk po drugiej stronie wciąż wciśnięty.
/// Pod kursorem pojawia się prawie niewidoczne okienko, wstrzyknięte wciśnięcie trafia w nie i zaczyna systemowe
/// przeciąganie plików — dalsze ruchy i puszczenie przycisku (też wstrzykiwane) upuszczają je tam, gdzie wskazuje kursor.
@MainActor
final class DragDropper: NSObject {
    static let shared = DragDropper()

    private var panel: NSPanel?
    private var urls: [URL] = []
    private var completion: ((Bool) -> Void)?
    private var started = false

    /// `press` wstrzykuje wciśnięcie lewego przycisku; `completion(true)` = pliki upuszczone, `false` = nie wyszło.
    func begin(_ urls: [URL], press: @escaping @Sendable () -> Void, completion: @escaping (Bool) -> Void) {
        finish(false)
        self.urls = urls
        self.completion = completion
        started = false
        let size: CGFloat = 48
        let mouse = NSEvent.mouseLocation
        let panel = NSPanel(contentRect: NSRect(x: mouse.x - size / 2, y: mouse.y - size / 2, width: size, height: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isOpaque = false
        // Całkiem przezroczyste okno przepuszcza kliknięcia — prawie przezroczyste już nie.
        panel.backgroundColor = NSColor(white: 1, alpha: 0.02)
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let view = DragSourceView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        view.owner = self
        panel.contentView = view
        panel.orderFrontRegardless()
        self.panel = panel
        // Okno musi już być na ekranie, zanim przyjdzie wciśnięcie.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { press() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, !self.started, self.panel === panel else { return }
            self.finish(false)
        }
    }

    fileprivate func mouseDown(_ event: NSEvent, in view: NSView) {
        guard !started, !urls.isEmpty else { return }
        started = true
        let items = urls.enumerated().map { index, url -> NSDraggingItem in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            let offset = CGFloat(index) * 6
            item.setDraggingFrame(NSRect(x: offset, y: -offset, width: 48, height: 48), contents: icon)
            return item
        }
        view.beginDraggingSession(with: items, event: event, source: self)
    }

    private func finish(_ dropped: Bool) {
        panel?.orderOut(nil)
        panel = nil
        let completion = completion
        self.completion = nil
        urls = []
        completion?(dropped)
    }
}

extension DragDropper: NSDraggingSource {
    nonisolated func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        [.copy, .move, .generic]
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        // Okienko nie jest już potrzebne — przeciąganie ma własny obrazek.
        MainActor.assumeIsolated { panel?.alphaValue = 0 }
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        MainActor.assumeIsolated { finish(operation != []) }
    }
}

private final class DragSourceView: NSView {
    weak var owner: DragDropper?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        owner?.mouseDown(event, in: self)
    }
}
