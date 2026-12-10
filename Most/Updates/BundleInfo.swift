import Foundation

/// Identyfikator i wersja aplikacji odczytane prosto z `Contents/Info.plist`.
///
/// Nie używamy `Bundle(url:)`: system trzyma obiekt `Bundle` dla danej ścieżki przez cały czas
/// działania procesu, więc po podmianie aplikacji w tym samym miejscu zwracałby starą wersję
/// (Orbit pokazywał wtedy dalej „Aktualizuj” i starą wersję).
struct BundleInfo: Equatable, Sendable {
    let bundleID: String?
    let version: String?

    init?(appURL: URL) {
        let plistURL = appURL.appending(path: "Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        bundleID = plist["CFBundleIdentifier"] as? String
        version = plist["CFBundleShortVersionString"] as? String
    }
}
