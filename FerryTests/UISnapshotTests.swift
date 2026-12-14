import AppKit
import SwiftUI
import XCTest
@testable import Ferry

/// Zrzuty ekranów interfejsu do PNG — do przeglądania wyglądu bez klikania po aplikacji (skill /zrzut).
/// Uruchamiane tylko na żądanie: `TEST_RUNNER_UI_SNAPSHOT_DIR=/ścieżka xcodebuild test -only-testing:FerryTests/UISnapshotTests`.
/// Dane wymyślone, w katalogu tymczasowym — prawdziwe sparowane urządzenia i ustawienia nie są czytane.
@MainActor
final class UISnapshotTests: XCTestCase {
    func testSnapshots() async throws {
        guard let dir = ProcessInfo.processInfo.environment["UI_SNAPSHOT_DIR"] else {
            throw XCTSkip("Ustaw TEST_RUNNER_UI_SNAPSHOT_DIR, żeby zrobić zrzuty.")
        }
        let support = FileManager.default.temporaryDirectory.appending(path: "ferry-snapshots-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let store = PeerStore(directory: support)
        store.save(PairedPeer(id: "pc-1", name: "PC w pokoju", platform: "windows", key: Data(repeating: 1, count: 32)))
        store.save(PairedPeer(id: "mac-2", name: "MacBook Air", platform: "macos", key: Data(repeating: 2, count: 32)))

        // Wybrana sekcja okna jest w UserDefaults.standard — przywracamy ją po zrzutach.
        let savedSection = UserDefaults.standard.object(forKey: "mainSection")
        defer { UserDefaults.standard.set(savedSection, forKey: "mainSection") }

        let defaults = UserDefaults(suiteName: "ferry.snapshots.\(UUID().uuidString)")!
        defaults.set("Mac Studio", forKey: "deviceName")
        defaults.set(true, forKey: "welcomeDone")
        let model = FerryModel(defaults: defaults, dataDirectory: support)
        // Stały adres dokumentacyjny uniezależnia układ od sieci komputera.
        model.addressProvider = { ["192.0.2.10"] }
        model.heard(Beacon(id: "pc-1", name: "PC w pokoju", platform: "windows", host: "192.168.1.20", port: 47800, seen: Date()))
        model.remember(.text("https://github.com/gaddlyfr/Ferry"), from: "PC w pokoju")
        model.remember(.text("Spotkanie o 17:00 — sala 12"), from: nil)

        let only = ProcessInfo.processInfo.environment["UI_SNAPSHOT_ONLY"]
        for section in MainSection.allCases where section != .phone && (only == nil || only == section.rawValue) {
            MainNavigation.shared.section = section
            try Snapshot.render(MainView().environment(model), width: 1120, height: 720, to: dir, name: "ferry-\(section.rawValue)")
        }
        try Snapshot.render(MenuBarView().environment(model), width: 360, to: dir, name: "ferry-menu")

        let freshDefaults = UserDefaults(suiteName: "ferry.snapshots.\(UUID().uuidString)")!
        freshDefaults.set("Mac Studio", forKey: "deviceName")
        let fresh = FerryModel(defaults: freshDefaults, dataDirectory: support)
        fresh.welcomeDone = false
        try Snapshot.render(MainView().environment(fresh), width: 1120, height: 720, to: dir, name: "ferry-welcome")
    }
}

/// Renderuje widok SwiftUI w ukrytym oknie (ciemny wygląd) i zapisuje PNG w skali 2×.
@MainActor
enum Snapshot {
    static func render<V: View>(_ view: V, width: CGFloat, height: CGFloat? = nil, to dir: String, name: String) throws {
        let language = ProcessInfo.processInfo.environment["UI_SNAPSHOT_LANGUAGE"]
        let root = view.environment(\.locale, language.map { Locale(identifier: $0) } ?? .current)
            .environment(\.colorScheme, .dark).preferredColorScheme(.dark)
        let host = NSHostingView(rootView: root)
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = CGRect(x: 0, y: 0, width: width, height: height ?? 100)
        if height == nil {
            host.layoutSubtreeIfNeeded()
            host.frame.size.height = max(100, host.fittingSize.height)
        }
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .black
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        let scale: CGFloat = 2
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width * scale), pixelsHigh: Int(host.bounds.height * scale),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: rep)
        window.orderOut(nil)
        let url = URL(fileURLWithPath: dir).appending(path: name + ".png")
        try rep.representation(using: .png, properties: [:])!.write(to: url)
    }
}
