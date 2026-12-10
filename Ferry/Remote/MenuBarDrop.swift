import AppKit
import Carbon.HIToolbox

/// Upuszczanie plików na ikonę Ferry w pasku menu. Ikona należy do SwiftUI (MenuBarExtra), więc nakładamy na jej
/// przycisk przezroczysty widok, który przyjmuje pliki, a kliknięcia przekazuje do przycisku.
@MainActor
enum MenuBarDrop {
    private static var installed = false

    static func install(onDrop: @escaping ([URL]) -> Void, attempt: Int = 0) {
        guard !installed else { return }
        guard let button = statusButton() else {
            // Przycisk pojawia się chwilę po starcie.
            if attempt < 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { install(onDrop: onDrop, attempt: attempt + 1) }
            }
            return
        }
        let overlay = DropOverlay(button: button, onDrop: onDrop)
        overlay.frame = button.bounds
        overlay.autoresizingMask = [.width, .height]
        button.addSubview(overlay)
        installed = true
    }

    private static func statusButton() -> NSButton? {
        for window in NSApp.windows where String(describing: type(of: window)).contains("StatusBar") {
            if let button = find(in: window.contentView) { return button }
        }
        return nil
    }

    private static func find(in view: NSView?) -> NSButton? {
        guard let view else { return nil }
        if let button = view as? NSButton, String(describing: type(of: button)).contains("StatusBar") { return button }
        for sub in view.subviews { if let found = find(in: sub) { return found } }
        return nil
    }
}

private final class DropOverlay: NSView {
    weak var button: NSButton?
    let onDrop: ([URL]) -> Void

    init(button: NSButton, onDrop: @escaping ([URL]) -> Void) {
        self.button = button
        self.onDrop = onDrop
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // Kliknięcia trafiają do prawdziwego przycisku (otwiera okienko Ferry).
    override func mouseDown(with event: NSEvent) { button?.mouseDown(with: event) }
    override func mouseUp(with event: NSEvent) { button?.mouseUp(with: event) }
    override func rightMouseDown(with event: NSEvent) { button?.rightMouseDown(with: event) }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        button?.highlight(true)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        button?.highlight(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        button?.highlight(false)
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        onDrop(urls)
        return true
    }
}

/// Globalny skrót ⌃⌥F: wysyła pliki zaznaczone w Finderze (Carbon — nie wymaga zgody „Dostępność”).
@MainActor
final class SendHotKey {
    static let shared = SendHotKey()
    var action: (() -> Void)?
    private var reference: EventHotKeyRef?
    private var handler: EventHandlerRef?

    func register() {
        guard reference == nil else { return }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            Task { @MainActor in SendHotKey.shared.action?() }
            return noErr
        }, 1, &type, nil, &handler)
        let id = EventHotKeyID(signature: OSType(0x4652_5259), id: 1) // "FRRY"
        RegisterEventHotKey(UInt32(kVK_ANSI_F), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &reference)
    }

    func unregister() {
        if let reference { UnregisterEventHotKey(reference) }
        reference = nil
    }

    /// Zaznaczenie w Finderze (przy pierwszym użyciu macOS zapyta o zgodę na sterowanie Finderem).
    static func finderSelection() -> [URL] {
        let source = """
        tell application "Finder"
            set out to {}
            repeat with anItem in (get selection)
                set end of out to POSIX path of (anItem as alias)
            end repeat
            return out
        end tell
        """
        var error: NSDictionary?
        guard let result = NSAppleScript(source: source)?.executeAndReturnError(&error), result.numberOfItems > 0 else { return [] }
        return (1...result.numberOfItems).compactMap { result.atIndex($0)?.stringValue }.map { URL(fileURLWithPath: $0) }
    }
}
