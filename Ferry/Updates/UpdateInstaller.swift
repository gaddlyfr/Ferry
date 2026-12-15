import AppKit
import CryptoKit
import Foundation

/// Instalacja aktualizacji jednym kliknięciem (bez zewnętrznych bibliotek):
/// pobranie .zip z wydania na GitHubie → rozpakowanie → sprawdzenie (bundle id, wersja, podpis) →
/// stara wersja do Kosza, nowa na jej miejsce → ponowne uruchomienie.
enum UpdateInstaller {
    enum State: Equatable, Sendable {
        case idle, downloading, verifying, installing, relaunching
        case failed(String)

        var isIdleOrFailed: Bool {
            switch self {
            case .idle, .failed: true
            default: false
            }
        }

        var title: String {
            switch self {
            case .idle: ""
            case .downloading: String(localized: "Pobieranie…")
            case .verifying: String(localized: "Sprawdzanie…")
            case .installing: String(localized: "Instalowanie…")
            case .relaunching: String(localized: "Ponowne uruchamianie…")
            case let .failed(message): message
            }
        }
    }

    enum InstallError: LocalizedError, Equatable {
        case untrustedSource
        case noApp
        case wrongBundle(String)
        case wrongVersion(String)
        case badSignature
        case badChecksum
        case cannotReplace(String)

        var errorDescription: String? {
            switch self {
            case .untrustedSource: String(localized: "Paczka nie pochodzi z GitHuba.")
            case .noApp: String(localized: "W paczce nie ma aplikacji.")
            case let .wrongBundle(id): String(localized: "Paczka zawiera inną aplikację (\(id)).")
            case let .wrongVersion(version): String(localized: "Paczka ma inną wersję (\(version)).")
            case .badSignature: String(localized: "Podpis aplikacji w paczce jest nieprawidłowy.")
            case .badChecksum: String(localized: "Pobrana paczka różni się od wydania na GitHubie (inna suma SHA-256).")
            case let .cannotReplace(message): String(localized: "Nie udało się podmienić aplikacji: \(message)")
            }
        }
    }

    /// Pobieramy tylko z GitHuba po HTTPS.
    static func isTrustedDownload(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return host == "github.com" || host.hasSuffix(".githubusercontent.com")
    }

    static func install(
        from zip: URL,
        expectedVersion: String,
        bundleID: String,
        target: URL,
        moveOldToTrash: Bool = true,
        sha256: String? = nil,
        progress: @escaping @Sendable (State) -> Void = { _ in }
    ) async throws -> URL {
        guard isTrustedDownload(zip) || zip.isFileURL else { throw InstallError.untrustedSource }
        let work = FileManager.default.temporaryDirectory.appending(path: "update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        progress(.downloading)
        let archive: URL
        if zip.isFileURL {
            archive = zip
        } else {
            let (downloaded, response) = try await URLSession.shared.download(from: zip)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            archive = work.appending(path: "update.zip")
            try FileManager.default.moveItem(at: downloaded, to: archive)
        }

        progress(.verifying)
        // Podpis ad hoc nie mówi, kto zbudował paczkę — suma z GitHuba potwierdza, że to dokładnie plik z wydania.
        if let sha256, try sha256Hex(of: archive) != sha256.lowercased() { throw InstallError.badChecksum }
        let unpacked = work.appending(path: "unpacked")
        try run("/usr/bin/ditto", ["-x", "-k", archive.path, unpacked.path])
        let app = try validate(in: unpacked, bundleID: bundleID, expectedVersion: expectedVersion)
        _ = try? run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", app.path])

        progress(.installing)
        return try replace(target: target, with: app, moveOldToTrash: moveOldToTrash)
    }

    /// SHA-256 pliku (czytanego kawałkami), małymi literami w hex.
    static func sha256Hex(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Szuka pakietu .app w rozpakowanym katalogu i sprawdza go.
    static func validate(in directory: URL, bundleID: String, expectedVersion: String) throws -> URL {
        let contents = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        guard let app = contents.first(where: { $0.pathExtension == "app" }), let info = BundleInfo(appURL: app) else { throw InstallError.noApp }
        let id = info.bundleID ?? "?"
        guard id == bundleID else { throw InstallError.wrongBundle(id) }
        let version = info.version ?? "?"
        guard VersionComparator.components(version) == VersionComparator.components(expectedVersion) else {
            throw InstallError.wrongVersion(version)
        }
        do {
            try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        } catch {
            throw InstallError.badSignature
        }
        return app
    }

    /// Gdzie zainstalować nową wersję. Aplikacja uruchomiona prosto z Pobranych (macOS uruchamia ją wtedy z kopii
    /// tylko do odczytu — „App Translocation”) albo z obrazu dysku nie może się podmienić w miejscu — wtedy /Applications
    /// (albo ~/Applications, gdy /Applications nie jest zapisywalny).
    static func installTarget(for bundle: URL, fileManager: FileManager = .default) -> URL {
        let readOnly = (try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
        guard readOnly || bundle.path.contains("/AppTranslocation/") else { return bundle }
        return applicationsTarget(named: bundle.lastPathComponent, fileManager: fileManager)
    }

    /// `/Applications/<nazwa>` (albo `~/Applications`, gdy do /Applications nie można pisać).
    static func applicationsTarget(named name: String, fileManager: FileManager = .default) -> URL {
        var directory = URL(fileURLWithPath: "/Applications", isDirectory: true)
        if !fileManager.isWritableFile(atPath: directory.path) {
            directory = fileManager.homeDirectoryForCurrentUser.appending(path: "Applications", directoryHint: .isDirectory)
            try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return directory.appending(path: name)
    }

    /// Przygotowuje nową wersję na woluminie docelowym, zanim odłoży starą.
    static func replace(target: URL, with app: URL, moveOldToTrash: Bool = true) throws -> URL {
        let fm = FileManager.default
        let parent = target.deletingLastPathComponent()
        let work = parent.appending(path: ".update-\(UUID().uuidString)")
        let staged = work.appending(path: "new").appending(path: target.lastPathComponent)
        let backup = work.appending(path: target.lastPathComponent)
        do {
            try fm.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: app, to: staged)
            if fm.fileExists(atPath: target.path) {
                try fm.moveItem(at: target, to: backup)
            }
            do {
                try fm.moveItem(at: staged, to: target)
            } catch {
                if fm.fileExists(atPath: backup.path) {
                    try fm.moveItem(at: backup, to: target)
                }
                throw error
            }
        } catch {
            // Jeśli przywrócenie się nie powiodło, zostawiamy kopię zapasową obok aplikacji.
            if !fm.fileExists(atPath: backup.path) { try? fm.removeItem(at: work) }
            throw InstallError.cannotReplace(error.localizedDescription)
        }
        if moveOldToTrash, fm.fileExists(atPath: backup.path) {
            try? fm.trashItem(at: backup, resultingItemURL: nil)
        }
        // Na woluminie bez Kosza usuwamy kopię dopiero po udanej podmianie.
        try? fm.removeItem(at: work)
        return target
    }

    /// Uruchamia nową wersję po zamknięciu bieżącej.
    @MainActor
    static func relaunch(_ app: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", app.path]
        try? process.run()
        NSApp.terminate(nil)
    }

    @discardableResult
    static func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "UpdateInstaller", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: output])
        }
        return output
    }
}
