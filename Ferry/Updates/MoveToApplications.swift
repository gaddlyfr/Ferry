import AppKit

/// Uruchomienie prosto z Pobranych (albo z obrazu dysku): macOS daje wtedy kopię tylko do odczytu, przez co psują się
/// aktualizacje i zgody. Ferry pyta raz, czy przenieść się do Aplikacji, i uruchamia się stamtąd.
enum MoveToApplications {
    /// Czy ta lokalizacja wymaga przeniesienia (poza Aplikacjami).
    static func needsMove(_ bundle: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let path = bundle.standardizedFileURL.path
        if path.contains("/AppTranslocation/") { return true }
        let applications = ["/Applications/", home.appending(path: "Applications").path + "/"]
        if applications.contains(where: { path.hasPrefix($0) }) { return false }
        // Zbudowane z Xcode / skryptów — nie pytamy.
        if path.contains("/DerivedData/") || path.contains("/Build/Products/") || path.contains("/build/") { return false }
        return true
    }

    @MainActor
    static func offerIfNeeded() {
        let bundle = Bundle.main.bundleURL
        let defaults = UserDefaults.standard
        guard needsMove(bundle), !defaults.bool(forKey: "moveToApplicationsDeclined") else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = String(localized: "Przenieść Ferry do Aplikacji?")
        alert.informativeText = String(localized: "Ferry działa teraz z folderu Pobrane (albo z obrazu dysku). Stamtąd nie zaktualizuje się sam, a macOS może gubić zgody. Po przeniesieniu Ferry uruchomi się ponownie z Aplikacji.")
        alert.addButton(withTitle: String(localized: "Przenieś do Aplikacji"))
        alert.addButton(withTitle: String(localized: "Nie teraz"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Nie pytaj więcej")
        let answer = alert.runModal()
        if alert.suppressionButton?.state == .on { defaults.set(true, forKey: "moveToApplicationsDeclined") }
        guard answer == .alertFirstButtonReturn else { return }
        do {
            let moved = try move(bundle)
            UpdateInstaller.relaunch(moved)
        } catch {
            let failure = NSAlert()
            failure.messageText = String(localized: "Nie udało się przenieść Ferry")
            failure.informativeText = String(localized: "Przeciągnij Ferry.app do folderu Aplikacje w Finderze i otwórz go stamtąd.\n\n\(error.localizedDescription)")
            failure.runModal()
        }
    }

    /// Kopia do Aplikacji (stara wersja tam — do Kosza), bez znacznika kwarantanny; oryginał z Pobranych do Kosza.
    static func move(_ bundle: URL) throws -> URL {
        let fileManager = FileManager.default
        let original = originalLocation(of: bundle)
        let target = UpdateInstaller.applicationsTarget(named: bundle.lastPathComponent)
        let work = fileManager.temporaryDirectory.appending(path: "move-\(UUID().uuidString)")
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: work) }
        let copy = work.appending(path: bundle.lastPathComponent)
        try fileManager.copyItem(at: original ?? bundle, to: copy)
        _ = try? UpdateInstaller.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", copy.path])
        let installed = try UpdateInstaller.replace(target: target, with: copy)
        if let original, original.standardizedFileURL != target.standardizedFileURL {
            try? fileManager.trashItem(at: original, resultingItemURL: nil)
        }
        return installed
    }

    /// Prawdziwe miejsce aplikacji uruchomionej z kopii „App Translocation” (funkcja Security, szukana dynamicznie).
    static func originalLocation(of bundle: URL) -> URL? {
        guard bundle.path.contains("/AppTranslocation/") else { return bundle }
        typealias Function = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
              let symbol = dlsym(handle, "SecTranslocateCreateOriginalPathForURL") else { return nil }
        let function = unsafeBitCast(symbol, to: Function.self)
        return function(bundle as CFURL, nil)?.takeRetainedValue() as URL?
    }
}
