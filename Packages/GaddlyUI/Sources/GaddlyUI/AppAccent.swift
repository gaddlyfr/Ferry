import AppKit
import Observation
import SwiftUI

public enum AppAccent: Hashable, Sendable {
    case violet, white, blue, mint, amber, coral, pink

    case custom(UInt32)

    public static let presets: [AppAccent] = [.violet, .white, .blue, .mint, .amber, .coral, .pink]

    public var rawValue: String {
        switch self {
        case .violet: "violet"
        case .white: "white"
        case .blue: "blue"
        case .mint: "mint"
        case .amber: "amber"
        case .coral: "coral"
        case .pink: "pink"
        case .custom(let rgb): String(format: "#%06X", rgb & 0xFFFFFF)
        }
    }

    public init?(rawValue: String) {
        if let preset = Self.presets.first(where: { $0.rawValue == rawValue }) {
            self = preset
        } else if rawValue.first == "#", rawValue.count == 7,
                  rawValue.dropFirst().allSatisfy(\.isHexDigit),
                  let rgb = UInt32(rawValue.dropFirst(), radix: 16) {
            self = .custom(rgb)
        } else {
            return nil
        }
    }

    public static func rgb(_ color: Color) -> UInt32? {
        guard let c = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        func byte(_ v: CGFloat) -> UInt32 { UInt32((max(0, min(1, v)) * 255).rounded()) }
        return byte(c.redComponent) << 16 | byte(c.greenComponent) << 8 | byte(c.blueComponent)
    }

    private static func luminance(_ rgb: UInt32) -> Double {
        func linear(_ n: UInt32) -> Double {
            let v = Double(n & 255) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb >> 16) + 0.7152 * linear(rgb >> 8) + 0.0722 * linear(rgb)
    }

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
        case .custom(let value):
            (value, value, value)
        }
    }

    private func color(_ n: UInt32) -> Color {
        Color(.sRGB, red: Double(n >> 16) / 255, green: Double((n >> 8) & 255) / 255, blue: Double(n & 255) / 255)
    }

    public var base: Color { color(palette.0) }
    public var light: Color {
        if case .custom(let rgb) = self {
            // Jaśniejszy odcień do tekstu na ciemnym tle.
            let fraction = Self.luminance(rgb) < 0.24 ? 0.55 : 0.18
            func lift(_ n: UInt32) -> UInt32 {
                let v = n & 255
                return v + UInt32(Double(255 - v) * fraction)
            }
            return color(lift(rgb >> 16) << 16 | lift(rgb >> 8) << 8 | lift(rgb))
        }
        return color(palette.1)
    }
    public var deep: Color { color(palette.2) }
    public var gradientStart: Color {
        if case .custom = self { return base }
        return light
    }

    public var ink: Color {
        if case .custom(let rgb) = self { return Self.luminance(rgb) > 0.179 ? .black : .white }
        return self == .violet ? .white : .black
    }
}

/// Wspólny lokalny zapis kolorów Orbit i Lumen.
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

    public func savedColor(for id: String) -> AppAccent? {
        choices[id + ".custom"].flatMap(AppAccent.init(rawValue:))
    }

    public func set(_ accent: AppAccent, for id: String) throws {
        try set(accent, for: [id])
    }

    /// Jeden zapis i jedno powiadomienie dla całego zestawu.
    public func set(_ accent: AppAccent, for ids: [String]) throws {
        reload()
        var next = choices
        for id in ids {
            if case .custom = accent { next[id + ".custom"] = accent.rawValue }
            next[id] = accent == .violet ? nil : accent.rawValue
        }
        guard next != choices else { return }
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
