import AppKit
import Observation

/// Najnowsze wydanie aplikacji na GitHubie.
struct AppRelease: Equatable, Sendable {
    let version: String
    let url: URL
    let publishedAt: Date?
    /// Paczka .zip z aplikacją (z załączników wydania) — do instalacji jednym kliknięciem.
    var downloadURL: URL? = nil
    /// Suma SHA-256 paczki podana przez GitHuba (pole `digest` załącznika) — sprawdzana po pobraniu.
    var sha256: String? = nil
}

/// Porównywanie numerów wersji („v1.10.0” > „1.9.2”).
enum VersionComparator {
    static func components(_ version: String) -> [Int] {
        var text = version.trimmingCharacters(in: .whitespaces)
        if text.first == "v" || text.first == "V" { text.removeFirst() }
        return text.split(separator: ".").map { part in Int(part.prefix { $0.isNumber }) ?? 0 }
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = components(candidate), b = components(current)
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }
}

protocol ReleaseFetching: Sendable {
    func latestRelease(repository: String) async throws -> AppRelease
}

/// Publiczne API GitHuba (bez logowania). Wysyłany jest tylko adres repozytorium — żadnych danych o Tobie.
struct GitHubReleaseFetcher: ReleaseFetching {
    static let owner = "gaddlyfr"

    func latestRelease(repository: String) async throws -> AppRelease {
        // Lista, nie releases/latest: najnowsze wydanie może mieć tylko exe dla Windows (wersje platform mogą się różnić).
        guard let url = URL(string: "https://api.github.com/repos/\(Self.owner)/\(repository)/releases?per_page=20") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("\(repository)-UpdateCheck", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw URLError(.badServerResponse)
        }
        return try Self.parseList(data)
    }

    /// Lista wydań → najnowsze z paczką dla Maca (.zip); wersje robocze i testowe pomijane. Bez żadnego z zip — najnowsze (strona wydania).
    static func parseList(_ data: Data) throws -> AppRelease {
        guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw URLError(.cannotParseResponse) }
        var first: AppRelease?
        for item in list where item["draft"] as? Bool != true && item["prerelease"] as? Bool != true {
            guard let release = try? parse(JSONSerialization.data(withJSONObject: item)) else { continue }
            if release.downloadURL != nil { return release }
            if first == nil { first = release }
        }
        guard let first else { throw URLError(.cannotParseResponse) }
        return first
    }

    static func parse(_ data: Data) throws -> AppRelease {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let page = (json["html_url"] as? String).flatMap(URL.init(string:)) else {
            throw URLError(.cannotParseResponse)
        }
        let published = (json["published_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
        let asset = (json["assets"] as? [[String: Any]] ?? []).first { ($0["name"] as? String)?.lowercased().hasSuffix(".zip") == true }
        let zip = asset
            .flatMap { ($0["browser_download_url"] as? String).flatMap(URL.init(string:)) }
            .flatMap { UpdateInstaller.isTrustedDownload($0) ? $0 : nil }
        let digest = (asset?["digest"] as? String).flatMap { $0.lowercased().hasPrefix("sha256:") ? String($0.dropFirst(7)).lowercased() : nil }
        return AppRelease(version: tag, url: page, publishedAt: published, downloadURL: zip, sha256: zip == nil ? nil : digest)
    }
}

/// Sprawdza na GitHubie, czy jest nowsza wersja, i (domyślnie) sama ją instaluje:
/// pobiera w tle, podmienia aplikację i uruchamia ją ponownie — bez klikania.
@Observable
@MainActor
final class UpdateChecker {
    let repository: String
    let currentVersion: String
    private(set) var latest: AppRelease?
    private(set) var isChecking = false
    private(set) var lastChecked: Date?
    private(set) var lastError: String?
    private(set) var installState: UpdateInstaller.State = .idle
    /// Wersja, do której aplikacja właśnie się zaktualizowała (pokazywane przez dobę).
    private(set) var justUpdatedTo: String?

    /// Instaluj aktualizacje samodzielnie (domyślnie tak).
    var automaticInstall: Bool {
        didSet {
            defaults.set(automaticInstall, forKey: "autoInstallUpdates")
            if automaticInstall { Task { await installIfAllowed() } }
        }
    }

    /// Czy można teraz zrestartować aplikację (np. Sift nie w trakcie czyszczenia). Gdy nie — próbujemy później.
    @ObservationIgnored var canRestartNow: @MainActor () -> Bool = { true }

    var automaticChecks: Bool {
        didSet {
            defaults.set(automaticChecks, forKey: "checkForUpdates")
            if automaticChecks { startAutomaticChecks() } else { stopAutomaticChecks() }
        }
    }

    @ObservationIgnored private let fetcher: ReleaseFetching
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var timer: Timer?

    /// Co ile sprawdzamy GitHuba.
    static let interval: TimeInterval = 6 * 3600
    /// Co ile budzi się zegar (ponowna próba instalacji odłożonej aktualizacji).
    static let tick: TimeInterval = 30 * 60
    static var isRunningTests: Bool { ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil }

    init(
        repository: String,
        currentVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
        fetcher: ReleaseFetching = GitHubReleaseFetcher(),
        defaults: UserDefaults = .standard
    ) {
        self.repository = repository
        self.currentVersion = currentVersion
        self.fetcher = fetcher
        self.defaults = defaults
        automaticChecks = defaults.object(forKey: "checkForUpdates") as? Bool ?? true
        automaticInstall = defaults.object(forKey: "autoInstallUpdates") as? Bool ?? true
        lastChecked = defaults.object(forKey: "lastUpdateCheck") as? Date
        // Pierwsze uruchomienie nowej wersji → „Zaktualizowano do X” przez dobę.
        let previous = defaults.string(forKey: "lastRunVersion")
        if let previous, VersionComparator.isNewer(currentVersion, than: previous) {
            defaults.set(Date(), forKey: "updatedAt")
        }
        if let updatedAt = defaults.object(forKey: "updatedAt") as? Date, Date().timeIntervalSince(updatedAt) < 86_400,
           previous != nil {
            justUpdatedTo = currentVersion
        }
        defaults.set(currentVersion, forKey: "lastRunVersion")
    }

    func dismissJustUpdated() {
        justUpdatedTo = nil
        defaults.removeObject(forKey: "updatedAt")
    }

    var updateAvailable: Bool {
        latest.map { VersionComparator.isNewer($0.version, than: currentVersion) } ?? false
    }

    var latestVersionText: String {
        latest.map { $0.version.hasPrefix("v") ? String($0.version.dropFirst()) : $0.version } ?? ""
    }

    /// Sprawdzenie przy starcie i potem co 6 godzin; co 30 min ponowna próba odłożonej instalacji.
    func startAutomaticChecks() {
        guard automaticChecks, timer == nil, !Self.isRunningTests else { return }
        Task { await checkNow() }
        let timer = Timer(timeInterval: Self.tick, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                _ = Task {
                    if self.lastChecked.map({ Date().timeIntervalSince($0) >= Self.interval }) ?? true {
                        await self.checkNow()
                    } else {
                        await self.installIfAllowed()
                    }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stopAutomaticChecks() {
        timer?.invalidate()
        timer = nil
    }

    func checkNow() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        do {
            latest = try await fetcher.latestRelease(repository: repository)
            lastError = nil
        } catch {
            lastError = String(localized: "Nie udało się sprawdzić aktualizacji.")
        }
        lastChecked = Date()
        defaults.set(lastChecked, forKey: "lastUpdateCheck")
        await installIfAllowed()
    }

    var canInstall: Bool { updateAvailable && latest?.downloadURL != nil }

    /// Czy automatyczna instalacja powinna ruszyć teraz. Po nieudanej próbie tej samej wersji czekamy dobę.
    func shouldAutoInstall(now: Date = Date()) -> Bool {
        guard automaticInstall, canInstall, installState.isIdleOrFailed, let version = latest?.version else { return false }
        if defaults.string(forKey: "failedUpdateVersion") == version,
           let failedAt = defaults.object(forKey: "failedUpdateAt") as? Date, now.timeIntervalSince(failedAt) < 86_400 {
            return false
        }
        return true
    }

    /// Instaluje sama, jeśli wolno (ustawienie, wersja, aplikacja nie jest zajęta).
    func installIfAllowed() async {
        guard !Self.isRunningTests, shouldAutoInstall(), canRestartNow() else { return }
        await installUpdate()
        if case .failed = installState, let version = latest?.version {
            defaults.set(version, forKey: "failedUpdateVersion")
            defaults.set(Date(), forKey: "failedUpdateAt")
        }
    }

    /// Pobiera, sprawdza i instaluje nową wersję, a potem uruchamia aplikację ponownie.
    func installUpdate() async {
        guard let release = latest, let zip = release.downloadURL, installState.isIdleOrFailed else { return }
        installState = .downloading
        do {
            let target = UpdateInstaller.installTarget(for: Bundle.main.bundleURL)
            let installed = try await UpdateInstaller.install(
                from: zip,
                expectedVersion: release.version,
                bundleID: Bundle.main.bundleIdentifier ?? "",
                target: target,
                sha256: release.sha256
            ) { [weak self] state in
                Task { @MainActor in self?.installState = state }
            }
            installState = .relaunching
            UpdateInstaller.relaunch(installed)
        } catch {
            installState = .failed(error.localizedDescription)
        }
    }

    func openReleasePage() {
        guard let url = latest?.url else { return }
        NSWorkspace.shared.open(url)
    }
}
