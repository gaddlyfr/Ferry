import AppKit
import Observation
import SwiftUI

public enum AppAccent: String, CaseIterable, Sendable {
    case violet, white, blue, mint, amber, coral, pink

    // Kolor główny, jasny i końcowy odcień gradientu.
    private var palette: (UInt32, UInt32, UInt32) {
        switch self {
        case .violet: (0x8B5CF6, 0xB79CFF, 0x6A3CF0)
        case .white:  (0xFFFFFF, 0xFFFFFF, 0xC8CBD1)
        case .blue:   (0x54ADFF, 0x91D4FF, 0x469BFF)
        case .mint:   (0x44D9AE, 0x9BF3D6, 0x25C9A0)
        case .amber:  (0xFFB343, 0xFFDB8A, 0xFF983D)
        case .coral:  (0xFF7971, 0xFFABA0, 0xFF7266)
        case .pink:   (0xFF81C2, 0xFFACDC, 0xF779BC)
        }
    }

    private func color(_ n: UInt32) -> Color {
        Color(.sRGB, red: Double(n >> 16) / 255, green: Double((n >> 8) & 255) / 255, blue: Double(n & 255) / 255)
    }

    public var base: Color { color(palette.0) }
    public var light: Color { color(palette.1) }
    public var deep: Color { color(palette.2) }
    public var ink: Color { self == .violet ? .white : .black }
}

/// Orbit zapisuje wybór, inne aplikacje tylko odczytują lokalną paletę.
@Observable
public final class AccentStore {
    public static let shared = AccentStore()
    private static let changed = Notification.Name("com.local.orbit.appearanceChanged")
    private let file: URL?
    private var choices: [String: String] = [:]
    @ObservationIgnored private var changeToken: NSObjectProtocol?
    @ObservationIgnored private var activeToken: NSObjectProtocol?

    private convenience init() {
        let testing = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let file = URL.applicationSupportDirectory.appending(path: "Orbit/Appearance.json")
        self.init(file: testing ? nil : file)
    }

    public init(file: URL?) {
        self.file = file
        guard file != nil else { return }
        reload()
        changeToken = DistributedNotificationCenter.default().addObserver(
            forName: Self.changed, object: nil, queue: .main
        ) { [weak self] _ in self?.reload() }
        activeToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.reload() }
    }

    deinit {
        if let changeToken { DistributedNotificationCenter.default().removeObserver(changeToken) }
        if let activeToken { NotificationCenter.default.removeObserver(activeToken) }
    }

    public func reload() {
        guard let file else { return }
        let fresh = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))) ?? [:]
        if fresh != choices { choices = fresh }
    }

    public func accent(for id: String) -> AppAccent {
        choices[id].flatMap(AppAccent.init(rawValue:)) ?? .violet
    }

    public func set(_ accent: AppAccent, for id: String) throws {
        var next = choices
        next[id] = accent == .violet ? nil : accent.rawValue
        if let file {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
        }
        choices = next
        if file != nil {
            DistributedNotificationCenter.default().postNotificationName(Self.changed, object: nil, userInfo: nil, deliverImmediately: true)
        }
    }
}
