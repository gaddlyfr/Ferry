import AppKit
import Observation
import ServiceManagement
import UserNotifications

/// Urządzenie na liście: sparowane i/lub widoczne w sieci.
struct DeviceItem: Identifiable, Equatable {
    var id: String
    var name: String
    var platform: String
    var paired: Bool
    var online: Bool
    var host: String?
    var port: UInt16?
    /// Osiągnięte po adresie (Tailscale/VPN/inna podsieć), nie z rozgłoszeń.
    var direct = false
    /// Stały adres wpisany ręcznie.
    var manualHost: String?
    /// Niesparowane z włączonym trybem gościa — można mu wysłać pliki.
    var acceptsGuests = false
    /// Rozłączony (sparowany, ale nic z nim nie wymieniamy) — wtedy `online` jest false, a `nearby` mówi, czy jest w sieci.
    var disconnected = false
    /// Druga strona rozłączyła ten Mac.
    var pausedByPeer = false
    /// Widać go w sieci, ale ostatnie połączenie nie wyszło pod żadnym znanym adresem.
    var unreachable = false
    /// Przyczyna, gdy `unreachable` (do porady, co sprawdzić).
    var failure: ConnectFailure?
    /// …bo zamknęła Ferry (wróci samo, gdy go uruchomi, jeśli obie strony łączą się automatycznie).
    var peerQuit = false
    var nearby = false

    var symbol: String { platform == "windows" ? "desktopcomputer" : "laptopcomputer" }
}

/// Prośba czekająca na „Akceptuj” / „Odrzuć” (przychodzące pliki, zmiany w Ferry Sync).
struct ApprovalRequest: Identifiable, Equatable {
    let id: UUID
    let title: String
    let detail: String
    let deadline: Date
}

/// Przesyłanie (pliki) do pokazania z postępem.
struct Transfer: Identifiable, Equatable {
    enum State: Equatable { case running, done, failed(String) }

    let id: UUID
    var peerName: String
    var incoming: Bool
    var peerID: String?
    var files: Int = 0
    var totalBytes: Int64 = 0
    var doneBytes: Int64 = 0
    var state: State = .running
    var urls: [URL] = []
    var date = Date()
    /// Średnia prędkość z ostatnich sekund (bajty/s).
    var bytesPerSecond: Double = 0
    /// Numer próby po zerwaniu połączenia (0 = pierwsza).
    var retry = 0
    /// Przesyłka w grupie.
    var groupID: String?
    private var sample: (date: Date, bytes: Int64)?

    init(id: UUID, peerName: String, incoming: Bool, totalBytes: Int64 = 0) {
        self.id = id
        self.peerName = peerName
        self.incoming = incoming
        self.totalBytes = totalBytes
    }

    var progress: Double { totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : (state == .running ? 0 : 1) }

    /// Szacowany czas do końca.
    var remaining: TimeInterval? {
        guard state == .running, bytesPerSecond > 1, totalBytes > doneBytes else { return nil }
        return Double(totalBytes - doneBytes) / bytesPerSecond
    }

    /// Nowy pomiar: wygładzona prędkość (żeby liczba nie skakała).
    mutating func update(bytes: Int64, now: Date = Date()) {
        if let sample, now.timeIntervalSince(sample.date) >= 0.25, bytes >= sample.bytes {
            let instant = Double(bytes - sample.bytes) / now.timeIntervalSince(sample.date)
            bytesPerSecond = bytesPerSecond == 0 ? instant : bytesPerSecond * 0.7 + instant * 0.3
            self.sample = (now, bytes)
        } else if sample == nil || bytes < (sample?.bytes ?? 0) {
            sample = (now, bytes)
        }
        doneBytes = bytes
    }

    static func == (a: Transfer, b: Transfer) -> Bool {
        a.id == b.id && a.state == b.state && a.doneBytes == b.doneBytes && a.files == b.files && a.retry == b.retry
            && a.urls == b.urls && a.bytesPerSecond == b.bytesPerSecond
    }
}

/// Wpis historii schowka (tylko w pamięci, znika po zamknięciu Ferry).
struct ClipItem: Identifiable, Equatable {
    let id = UUID()
    let content: ClipboardContent
    /// nil = z tego komputera.
    let from: String?
    let date: Date

    var preview: String {
        switch content {
        case let .text(text): text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        case .image: String(localized: "Obrazek")
        }
    }
}

/// Okienko parowania z kodem.
struct PairingPrompt: Identifiable, Equatable {
    let id: String
    let name: String
    let platform: String
    let code: String
    let incoming: Bool
    /// Użytkownik już zatwierdził — czekamy na drugi komputer.
    var waiting = false
}

/// Do kiedy tryb gościa jest włączony — czytane z wątków sieci.
final class GuestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var until = Date.distantPast

    var active: Bool { lock.withLock { Date() < until } }
    var remaining: TimeInterval { lock.withLock { max(0, until.timeIntervalSinceNow) } }

    func set(_ date: Date) { lock.withLock { until = date } }
}

@Observable
@MainActor
final class FerryModel {
    static let onlineWindow: TimeInterval = 15

    let identity: LocalIdentity
    let store: PeerStore
    let node: FerryNode
    let updates: UpdateChecker
    let downloads: URL
    private var discovery: Discovery?
    private let clipboard = ClipboardWatcher()
    private let defaults: UserDefaults

    private(set) var beacons: [String: Beacon] = [:]
    private(set) var paired: [PairedPeer] = []
    private(set) var transfers: [Transfer] = []
    private(set) var deviceErrors: [String: String] = [:]
    private(set) var busyDevices: Set<String> = []
    var pairingPrompt: PairingPrompt?
    var pairingError: String?
    private(set) var lastClipboard: (from: String, date: Date)?
    /// Ostatnie 20 wpisów schowka z obu komputerów.
    private(set) var clipHistory: [ClipItem] = []
    static let historyLimit = 20
    private(set) var startError: String?
    private var pairingContinuation: CheckedContinuation<Bool, Never>?
    private var tick: Timer?
    /// Historia przesyłania (200 ostatnich, na dysku).
    let history: TransferHistory
    /// Kolejka „wyślij, gdy się pojawi”.
    let queue: SendQueue
    /// Grupy połączeń (PROTOCOL 9).
    let groupStore: GroupStore
    var groups: [FerryGroup] = []
    /// Trwające dołączanie z okna (id grupy).
    var joiningGroup: String?
    /// Ostatnia próba automatycznego sparowania z członkiem grupy i liczba nieudanych (id komputera).
    @ObservationIgnored var groupAttempts: [String: (at: Date, failures: Int)] = [:]
    /// Grupy ze wspólnym folderem (PROTOCOL 9.7) i ich stan.
    var syncGroupIDs: [String] = [] {
        didSet { defaults.set(syncGroupIDs, forKey: "syncGroupIDs") }
    }
    var groupSyncStates: [String: SyncPeerState] = [:]
    /// Klucze „grupa:komputer”: trwające rundy, ostatnie rundy, prośby o rundę, decyzje „Pytaj…”.
    @ObservationIgnored var groupSyncRunning: Set<String> = []
    @ObservationIgnored var groupSyncLast: [String: Date] = [:]
    @ObservationIgnored var groupSyncRequests: Set<String> = []
    @ObservationIgnored var groupSyncSignatures: [String: String] = [:]
    @ObservationIgnored var groupSyncSigning: Set<String> = []
    @ObservationIgnored var groupSyncDecisions: [String: (accept: Bool, until: Date)] = [:]
    /// Grupy, którym ten Mac nadaje ekran (do zamknięcia Ferry) — ich członkowie mogą go oglądać (PROTOCOL 9.8).
    var streamingGroupIDs: Set<String> = []
    /// Grupy, których członkowie mogą oglądać ten ekran i sterować tym Makiem (bez ogólnych zgód w ustawieniach).
    var groupControlIDs: [String] = [] {
        didSet { defaults.set(groupControlIDs, forKey: "groupControlIDs") }
    }
    /// Kto nadaje ekran grupie (id grupy → id komputerów).
    var liveStreams: [String: Set<String>] = [:]
    /// Komu już powiedzieliśmy, że nadajemy („grupa:komputer”).
    @ObservationIgnored var streamAnnounced: Set<String> = []
    /// Zmienia się przy zmianie kolejki (odświeża wiersze urządzeń).
    private(set) var queueVersion = 0
    private var queueHold: [String: Date] = [:]

    // MARK: Ustawienia

    var deviceName: String {
        didSet { defaults.set(deviceName, forKey: "deviceName") }
    }
    var clipboardSync: Bool {
        didSet {
            defaults.set(clipboardSync, forKey: "clipboardSync")
            clipboardSync ? clipboard.start() : clipboard.stop()
        }
    }
    var receiveFiles: Bool {
        didSet { defaults.set(receiveFiles, forKey: "receiveFiles") }
    }
    var revealReceived: Bool {
        didSet { defaults.set(revealReceived, forKey: "revealReceived") }
    }
    /// Pozwól sparowanym komputerom pobrać schowek na żądanie (ich skrót ⌃⌥V / Ctrl+Alt+V).
    var allowClipboardPull: Bool {
        didSet { defaults.set(allowClipboardPull, forKey: "allowClipboardPull") }
    }
    /// Skrót ⌃⌥V: wklej schowek drugiego komputera.
    var pasteHotkey: Bool {
        didSet {
            defaults.set(pasteHotkey, forKey: "pasteHotkey")
            pasteHotkey ? PasteHotKey.shared.register() : PasteHotKey.shared.unregister()
        }
    }
    /// Otwieranie głównego okna po ręcznym uruchomieniu Ferry (przy logowaniu — tylko pasek menu).
    var showWindowAtLaunch: Bool {
        didSet { defaults.set(showWindowAtLaunch, forKey: "showWindowAtLaunch") }
    }

    /// Ekran powitalny w głównym oknie (nowe osoby: parowanie, zgody macOS, Ferry Sync). Kto ma już sparowany komputer — bez niego.
    var welcomeDone = true {
        didSet { defaults.set(welcomeDone, forKey: "welcomeDone") }
    }

    /// Przychodzące pliki czekają na „Akceptuj” (powiadomienie i pasek w oknie/menu).
    var confirmIncomingFiles: Bool {
        didSet { defaults.set(confirmIncomingFiles, forKey: "confirmIncomingFiles") }
    }

    /// Zmiana albo usunięcie mojego pliku przez Ferry Sync czeka na „Akceptuj”.
    var confirmSyncChanges: Bool {
        didSet { defaults.set(confirmSyncChanges, forKey: "confirmSyncChanges") }
    }

    /// Pozwól sparowanym komputerom widzieć stan tego Maca (bateria, procesor, pamięć, dysk).
    var shareStatus: Bool {
        didSet { defaults.set(shareStatus, forKey: "shareStatus") }
    }
    /// Komputery, z którymi synchronizujemy — każdy ma własny folder w `~/Ferry Sync` (nazwa komputera).
    private(set) var syncPeerIDs: [String] = [] {
        didSet { defaults.set(syncPeerIDs, forKey: "syncPeerIDs") }
    }

    // MARK: Ekran i sterowanie

    /// Pozwól sparowanym komputerom oglądać ten ekran / sterować myszą i klawiaturą.
    var allowScreenView: Bool { didSet { defaults.set(allowScreenView, forKey: "allowScreenView") } }
    var allowControl: Bool { didSet { defaults.set(allowControl, forKey: "allowControl") } }
    var swapCommandControl: Bool {
        didSet {
            defaults.set(swapCommandControl, forKey: "swapCommandControl")
            injector.swapCommandControl = swapCommandControl
        }
    }
    /// Skrót ⌃⌥F „wyślij zaznaczone w Finderze”.
    var sendHotkey: Bool {
        didSet {
            defaults.set(sendHotkey, forKey: "sendHotkey")
            sendHotkey ? SendHotKey.shared.register() : SendHotKey.shared.unregister()
        }
    }
    /// Wspólna mysz: komputery, na które wyjeżdża kursor — każdy przez swoją krawędź (od 2.3 kilka naraz).
    var sharedPeerIDs: [String] {
        didSet {
            defaults.set(sharedPeerIDs, forKey: "sharedPeerIDs")
            updateSharedMouse()
        }
    }
    /// Pierwszy komputer wspólnej myszy (⌃⌥K, ⌃⌥V); ustawienie zastępuje całą listę.
    var sharedPeerID: String? {
        get { sharedPeerIDs.first }
        set { sharedPeerIDs = newValue.map { [$0] } ?? [] }
    }
    /// Krawędź całego pulpitu dla komputera bez własnego układu.
    private var sharedEdges: [String: ScreenEdge] {
        didSet { defaults.set(sharedEdges.mapValues(\.rawValue), forKey: "sharedEdges") }
    }
    /// Szybkość kursora na drugim komputerze (mnożnik ruchu).
    var sharedSpeed: Double {
        didSet {
            defaults.set(sharedSpeed, forKey: "sharedSpeed")
            applySharedOptions()
        }
    }
    /// Ochrona przed przypadkowym przejściem: „dociśnięcie” do krawędzi w sekundach (0 = od razu).
    var sharedEdgeDelay: Double {
        didSet {
            defaults.set(sharedEdgeDelay, forKey: "sharedEdgeDelay")
            applySharedOptions()
        }
    }
    /// Bez przejścia przy rogach monitora.
    var sharedDeadCorners: Bool {
        didSet {
            defaults.set(sharedDeadCorners, forKey: "sharedDeadCorners")
            applySharedOptions()
        }
    }
    /// Skróty ⌃⌥K (przełącz) i ⌃⌥L (zablokuj kursor na tym Macu).
    var sharedHotkeys: Bool {
        didSet {
            defaults.set(sharedHotkeys, forKey: "sharedHotkeys")
            applySharedOptions()
        }
    }
    /// Pierścień wokół kursora po przejściu wspólnej myszy.
    var sharedHighlight: Bool {
        didSet {
            defaults.set(sharedHighlight, forKey: "sharedHighlight")
            CursorRing.isEnabled = sharedHighlight
        }
    }
    /// Kursor zablokowany na tym Macu (⌃⌥L albo przełącznik) — nie wyjeżdża przez krawędź. Nie zapamiętywane.
    var sharedLocked = false {
        didSet {
            if sharedMouse.isLocked != sharedLocked { sharedMouse.isLocked = sharedLocked }
        }
    }
    /// Układy ekranów (komputer przy krawędzi jednego monitora); brak = cała krawędź pulpitu jak przed 1.4.
    private var kvmLayouts: [String: KvmLayout] {
        didSet { defaults.set(try? JSONEncoder().encode(kvmLayouts), forKey: "kvmLayouts") }
    }
    /// Kto teraz ogląda ten ekran / steruje nim (nazwy).
    private(set) var remoteViewers: [String] = []
    /// Którym komputerem teraz steruje wspólna mysz.
    private(set) var sharedActive: String?
    private var sharedIncoming = 0
    private(set) var sharedError: String?
    let capturer = ScreenCapturer()
    let injector = InputInjector()
    let sharedMouse = SharedMouseController()

    // MARK: Folder synchronizowany

    /// Folder główny; w nim po jednym folderze na komputer.
    let syncRoot = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Ferry Sync")
    /// Stan synchronizacji z jednym komputerem (do pokazania).
    struct SyncPeerState: Equatable {
        var syncing = false
        var state: String?
        var last: SyncReport?
    }
    private(set) var syncStates: [String: SyncPeerState] = [:]
    var syncingAny: Bool { syncStates.values.contains { $0.syncing } }
    @ObservationIgnored private var syncFolderNames: [String: String] = [:]
    @ObservationIgnored private var syncFolders: [String: SyncFolder] = [:]
    @ObservationIgnored private var syncSignatures: [String: String] = [:]
    /// Foldery, których skrót właśnie liczy się w tle (bez nakładania się kolejnych tyknięć).
    @ObservationIgnored private var syncSigning: Set<String> = []
    /// FSEvents na `~/Ferry Sync`: zmiana na dysku = sprawdzenie od razu; bez zmian folder przeglądany co `syncIdleScan` s.
    @ObservationIgnored private var syncWatcher: FolderWatcher?
    @ObservationIgnored private var syncScannedAt: [String: Date] = [:]
    @ObservationIgnored private var syncDirty: Set<String> = []
    /// Bez zgłoszonych zmian: co tyle sekund i tak przegląd (np. zmiany, których FSEvents nie widzi — dysk sieciowy).
    static let syncIdleScan: TimeInterval = 30
    @ObservationIgnored private var lastSyncRounds: [String: Date] = [:]
    @ObservationIgnored private var syncRequests: Set<String> = []
    private var syncTimer: Timer?
    private let supportDirectory: URL
    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            try? newValue ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
        }
    }

    static var isRunningTests: Bool { ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil }

    /// `dataDirectory` — inny katalog danych (testy, zrzuty interfejsu); domyślnie ~/Library/Application Support/Ferry.
    init(defaults: UserDefaults = .standard, dataDirectory: URL? = nil) {
        self.defaults = defaults
        let id: String
        if let saved = defaults.string(forKey: "deviceID") {
            id = saved
        } else {
            id = UUID().uuidString.lowercased()
            defaults.set(id, forKey: "deviceID")
        }
        let name = defaults.string(forKey: "deviceName") ?? Host.current().localizedName ?? "Mac"
        deviceName = name
        clipboardSync = defaults.object(forKey: "clipboardSync") as? Bool ?? true
        receiveFiles = defaults.object(forKey: "receiveFiles") as? Bool ?? true
        showWindowAtLaunch = defaults.object(forKey: "showWindowAtLaunch") as? Bool ?? true
        confirmIncomingFiles = defaults.bool(forKey: "confirmIncomingFiles")
        confirmSyncChanges = defaults.bool(forKey: "confirmSyncChanges")
        revealReceived = defaults.object(forKey: "revealReceived") as? Bool ?? false
        shareStatus = defaults.object(forKey: "shareStatus") as? Bool ?? true
        allowClipboardPull = defaults.object(forKey: "allowClipboardPull") as? Bool ?? true
        pasteHotkey = defaults.object(forKey: "pasteHotkey") as? Bool ?? true
        identity = LocalIdentity(id: id, name: String(name.prefix(64)))
        let support = dataDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Ferry")
        supportDirectory = support
        syncPeerIDs = defaults.stringArray(forKey: "syncPeerIDs") ?? []
        syncGroupIDs = defaults.stringArray(forKey: "syncGroupIDs") ?? []
        groupControlIDs = defaults.stringArray(forKey: "groupControlIDs") ?? []
        syncFolderNames = defaults.dictionary(forKey: "syncFolderNames") as? [String: String] ?? [:]
        allowScreenView = defaults.bool(forKey: "allowScreenView")
        allowControl = defaults.bool(forKey: "allowControl")
        swapCommandControl = defaults.object(forKey: "swapCommandControl") as? Bool ?? true
        sendHotkey = defaults.object(forKey: "sendHotkey") as? Bool ?? true
        // Przed 2.3 jeden komputer: „sharedPeerID”, „sharedEdge”, „kvmLayout” — przenoszone do list.
        let legacyPeer = defaults.string(forKey: "sharedPeerID")
        let peerIDs = defaults.stringArray(forKey: "sharedPeerIDs") ?? legacyPeer.map { [$0] } ?? []
        sharedPeerIDs = peerIDs
        var edges = (defaults.dictionary(forKey: "sharedEdges") as? [String: String] ?? [:]).compactMapValues(ScreenEdge.init(rawValue:))
        var layouts = defaults.data(forKey: "kvmLayouts").flatMap { try? JSONDecoder().decode([String: KvmLayout].self, from: $0) } ?? [:]
        if let legacyPeer, defaults.object(forKey: "sharedPeerIDs") == nil {
            if let edge = ScreenEdge(rawValue: defaults.string(forKey: "sharedEdge") ?? "") { edges[legacyPeer] = edge }
            if let legacy = defaults.data(forKey: "kvmLayout").flatMap({ try? JSONDecoder().decode(KvmLayout.self, from: $0) }) {
                layouts[legacyPeer] = legacy
            }
        }
        sharedEdges = edges
        kvmLayouts = layouts
        if legacyPeer != nil, defaults.object(forKey: "sharedPeerIDs") == nil {
            defaults.set(peerIDs, forKey: "sharedPeerIDs")
            defaults.set(edges.mapValues(\.rawValue), forKey: "sharedEdges")
            defaults.set(try? JSONEncoder().encode(layouts), forKey: "kvmLayouts")
        }
        sharedSpeed = min(max(defaults.object(forKey: "sharedSpeed") as? Double ?? 1, SharedMouseTap.Options.speedRange.lowerBound),
                          SharedMouseTap.Options.speedRange.upperBound)
        sharedEdgeDelay = defaults.object(forKey: "sharedEdgeDelay") as? Double ?? 0
        sharedDeadCorners = defaults.bool(forKey: "sharedDeadCorners")
        sharedHotkeys = defaults.object(forKey: "sharedHotkeys") as? Bool ?? true
        let highlight = defaults.object(forKey: "sharedHighlight") as? Bool ?? true
        sharedHighlight = highlight
        CursorRing.isEnabled = highlight
        store = PeerStore(directory: support)
        history = TransferHistory(directory: support)
        queue = SendQueue(directory: support)
        groupStore = GroupStore(directory: support)
        downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].appending(path: "Ferry")
        node = FerryNode(identity: identity, store: store, downloads: downloads)
        node.groups = groupStore
        groups = groupStore.all
        updates = UpdateChecker(repository: "Ferry")
        paired = store.all
        welcomeDone = defaults.object(forKey: "welcomeDone") as? Bool ?? !paired.isEmpty
        autoConnectOff = Set(defaults.stringArray(forKey: "autoConnectOff") ?? [])
        disconnectedIDs = autoConnectOff
        injector.swapCommandControl = swapCommandControl
        node.delegate = self
        updates.canRestartNow = { [weak self] in
            guard let self else { return true }
            return self.pairingPrompt == nil && !self.transfers.contains { $0.state == .running } && self.remoteViewers.isEmpty
                && self.sharedActive == nil && !self.syncingAny
        }
        clipboard.onChange = { [weak self] content in
            self?.remember(content, from: nil)
            self?.broadcastClipboard(content)
        }
        guard !Self.isRunningTests else { return }
        start()
    }

    private func start() {
        migrateLegacySync()
        // Po wybudzeniu: nasłuch sprawdzony od razu, rozgłoszenie i sprawdzenie niesłyszanych komputerów bez czekania.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.recoverAfterWake() }
        }
        // Blokada ekranu, uśpienie, zmiana użytkownika: kursor wraca do właściciela — inaczej zostawał schowany
        // i odczepiony (albo sterował drugim komputerem spod ekranu blokady).
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.returnCursorForLock() }
            }
        }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil,
                                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.returnCursorForLock() }
        }
        do {
            try node.start()
        } catch {
            startError = String(localized: "Nie udało się otworzyć portu \(FerryNode.defaultPort). Inny program go używa?")
            return
        }
        let discovery = Discovery(identity: identity, tcpPort: node.port) { [weak self] beacon in
            Task { @MainActor in self?.heard(beacon) }
        }
        let gate = guestGate
        discovery.guest = { gate.active }
        discovery.groups = { [groupStore] in groupStore.all.map { AdvertisedGroup(id: $0.id, name: $0.name) } }
        node.guestAllowed = { gate.active }
        discovery.start()
        self.discovery = discovery
        if clipboardSync { clipboard.start() }
        FileReceiver.removeStalePartials(in: downloads)
        Self.cleanupDragFolders()
        let syncTimer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncTick() }
        }
        syncTimer.tolerance = 1 // łączone wybudzenia — mniej zużycia baterii w tle
        RunLoop.main.add(syncTimer, forMode: .common)
        self.syncTimer = syncTimer
        injector.viewBounds = { [capturer] in capturer.currentBounds }
        sharedMouse.node = node
        sharedMouse.target = { [weak self] id in self?.sharedTarget(id) }
        sharedMouse.layouts = { [weak self] in self?.sharedLayouts ?? [] }
        sharedMouse.onChange = { [weak self] name in self?.sharedActive = name }
        sharedMouse.onError = { [weak self] message in self?.sharedError = message }
        sharedMouse.onLockChange = { [weak self] locked in self?.sharedLocked = locked }
        applySharedOptions()
        updateSharedMouse()
        let tick = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.prune() }
        }
        tick.tolerance = 1
        RunLoop.main.add(tick, forMode: .common)
        self.tick = tick
        updates.startAutomaticChecks()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // MARK: Urządzenia

    var devices: [DeviceItem] {
        let now = Date()
        var items: [DeviceItem] = paired.map { peer in
            let beacon = beacons[peer.id]
            let heard = beacon.map { now.timeIntervalSince($0.seen) < Self.onlineWindow } ?? false
            let reached = heard ? nil : self.reached[peer.id].flatMap { now.timeIntervalSince($0.at) < Self.reachWindow ? $0 : nil }
            let disconnected = disconnectedIDs.contains(peer.id)
            let pausedByPeer = remotePausedIDs.contains(peer.id)
            var item = DeviceItem(id: peer.id, name: beacon?.name ?? peer.name, platform: peer.platform, paired: true,
                                  online: (heard || reached != nil) && !disconnected && !pausedByPeer)
            item.disconnected = disconnected
            item.pausedByPeer = pausedByPeer
            item.unreachable = item.online && node.addresses.isUnreachable(peer.id)
            item.failure = item.unreachable ? node.addresses.failureReason(peer.id) : nil
            item.peerQuit = pausedByPeer && peerQuitIDs.contains(peer.id)
            item.nearby = heard || reached != nil
            item.direct = reached != nil
            item.manualHost = peer.manualHost
            if heard {
                item.host = beacon?.host
                item.port = beacon?.port
            } else if let reached {
                item.host = reached.host
                item.port = reached.port
            } else if let manual = peer.manualHost {
                item.host = manual
                item.port = peer.manualPort
            } else {
                item.host = peer.lastHost
                item.port = peer.lastPort
            }
            return item
        }
        for beacon in beacons.values where !items.contains(where: { $0.id == beacon.id }) {
            guard now.timeIntervalSince(beacon.seen) < Self.onlineWindow else { continue }
            var item = DeviceItem(id: beacon.id, name: beacon.name, platform: beacon.platform, paired: false, online: true,
                                  host: beacon.host, port: beacon.port)
            item.acceptsGuests = beacon.guest
            items.append(item)
        }
        return items.sorted {
            if $0.paired != $1.paired { return $0.paired }
            if $0.online != $1.online { return $0.online }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    var onlinePaired: [DeviceItem] { devices.filter { $0.paired && $0.online } }

    // MARK: Rozłączanie (bez zapominania)

    /// Rozłączone komputery: zostają sparowane, ale nic z nimi nie wymieniamy (ich połączenia są odrzucane).
    private(set) var disconnectedIDs: Set<String> = []
    /// Komputery bez „Łącz automatycznie” — po uruchomieniu Ferry są rozłączone, dopóki nie klikniesz „Połącz”.
    private(set) var autoConnectOff: Set<String> = [] {
        didSet { defaults.set(Array(autoConnectOff).sorted(), forKey: "autoConnectOff") }
    }

    /// Komputery, które rozłączyły ten Mac (powiadomienie `pause` albo odmowa `paused`); sprawdzane co 20 s.
    private(set) var remotePausedIDs: Set<String> = []

    func disconnect(_ device: DeviceItem) {
        // Moja decyzja (nie skutek rozłączenia przez drugą stronę) — trzyma się, dopóki nie kliknę „Połącz”.
        remotePausedIDs.remove(device.id)
        tellPeer(device, paused: true)
        applyDisconnect(device.id)
    }

    /// Co zrobić z połączeniem od tego komputera (PROTOCOL 8.5).
    enum SessionDecision: Equatable { case allow, refuse, reconnect }

    /// Rozłączony tylko dlatego, że druga strona nas rozłączyła, a ona znowu normalnie się odzywa → połączyła się
    /// z powrotem (np. „resume” nie dotarło albo stara wersja go nie wysyła) — łączymy się też. Moje własne rozłączenie
    /// (albo „Łącz automatycznie” wyłączone) trzyma się do „Połącz”.
    nonisolated static func sessionDecision(disconnected: Bool, pausedByPeer: Bool, autoConnectOff: Bool) -> SessionDecision {
        guard disconnected else { return .allow }
        return pausedByPeer && !autoConnectOff ? .reconnect : .refuse
    }

    /// „Połącz” po którejkolwiek stronie łączy obie (druga dostaje „resume”).
    func connect(_ device: DeviceItem) {
        disconnectedIDs.remove(device.id)
        remotePausedIDs.remove(device.id)
        peerQuitIDs.remove(device.id)
        tellPeer(device, paused: false)
        refreshNow()
    }

    /// Rozłączenie tutaj: nic nie wymieniamy, trwające rozmowy (podgląd, sterowanie, wspólna mysz) są przerywane.
    private func applyDisconnect(_ peerID: String) {
        disconnectedIDs.insert(peerID)
        deviceErrors[peerID] = nil
        peerStatus[peerID] = nil
        node.dropSessions(of: peerID)
        ScreenViewerWindow.close(peerID: peerID)
        if sharedPeerIDs.contains(peerID), sharedActive != nil {
            sharedMouse.stop()
            updateSharedMouse()
        }
    }

    /// Komunikat błędu z poradą: przy braku połączenia — co sprawdzić (odmowa, brak odpowiedzi, brak trasy, sieć lokalna).
    func describe(_ error: Error, peerID: String) -> String {
        if case FerryError.unreachable = error, let reason = node.addresses.failureReason(peerID) { return reason.advice }
        return error.localizedDescription
    }

    /// Druga strona od razu wie, że jest rozłączona (i nie próbuje synchronizować ani wysyłać).
    private func tellPeer(_ device: DeviceItem, paused: Bool, reason: String? = nil) {
        guard let (peer, host, port) = address(of: device) else { return }
        Task { try? await node.notifyPause(paused, to: peer, host: host, port: port, reason: reason) }
    }

    /// Komputery, które zamknęły Ferry (do napisu „Ferry wyłączony na drugim komputerze”).
    private(set) var peerQuitIDs: Set<String> = []
    /// Po starcie: komputery, którym już wysłaliśmy „resume / auto” (każdemu raz, gdy pojawi się w sieci).
    @ObservationIgnored private var autoResumed: Set<String> = []

    /// Łączenie automatyczne po uruchomieniu: każdy sparowany komputer z „Łącz automatycznie” dostaje „resume / auto”,
    /// gdy tylko pojawi się w sieci — łączy się też, jeśli u siebie ma łączenie automatyczne (nawet po rozłączeniu po obu stronach).
    private func autoResumeTick() {
        for device in devices where device.paired && device.nearby && autoConnects(device) && !autoResumed.contains(device.id)
            && !(disconnectedIDs.contains(device.id) && !remotePausedIDs.contains(device.id)) { // moje rozłączenie w tej sesji trzyma się
            autoResumed.insert(device.id)
            tellPeer(device, paused: false, reason: "auto")
        }
    }

    /// Czy „resume” od drugiej strony łączy też tutaj: kliknięcie „Połącz” — zawsze; łączenie automatyczne po starcie —
    /// tylko gdy tutaj też jest włączone „Łącz automatycznie”.
    nonisolated static func resumeConnects(reason: String?, autoConnectOff: Bool) -> Bool {
        reason != "auto" || !autoConnectOff
    }

    /// Zamykanie Ferry: połączone komputery dostają „pause / quit” i rozłączają się od razu (najwyżej 1,5 s czekania).
    func announceQuit() async {
        let targets = onlinePaired.compactMap { address(of: $0) }
        guard !targets.isEmpty else { return }
        let node = node
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await withTaskGroup(of: Void.self) { sends in
                    for (peer, host, port) in targets {
                        sends.addTask { try? await node.notifyPause(true, to: peer, host: host, port: port, reason: "quit") }
                    }
                }
            }
            group.addTask { try? await Task.sleep(for: .seconds(1.5)) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Druga strona nas rozłączyła (powiadomienie albo odmowa `paused`) — rozłączamy się też tutaj; obie strony mają „Połącz”.
    func notePausedByPeer(_ peerID: String) {
        remotePausedIDs.insert(peerID)
        guard !disconnectedIDs.contains(peerID) else { return }
        applyDisconnect(peerID)
    }

    func autoConnects(_ device: DeviceItem) -> Bool { !autoConnectOff.contains(device.id) }

    func setAutoConnect(_ on: Bool, for device: DeviceItem) {
        if on { autoConnectOff.remove(device.id) } else { autoConnectOff.insert(device.id) }
    }

    func heard(_ beacon: Beacon) {
        let wasOnline = beacons[beacon.id].map { Date().timeIntervalSince($0.seen) < Self.onlineWindow } ?? false
        beacons[beacon.id] = beacon
        if store.peer(beacon.id) != nil {
            node.addresses.note(beacon.id, host: beacon.host, port: beacon.port, source: .beacon)
            store.touch(id: beacon.id, name: beacon.name, host: beacon.host, port: beacon.port)
            if !wasOnline { flushQueues() }
        }
        if !beacon.groups.isEmpty, !groups.isEmpty { reconcileGroups(with: beacon) }
    }

    private func prune() {
        let now = Date()
        beacons = beacons.filter { now.timeIntervalSince($0.value.seen) < 60 }
        paired = store.all
        node.ensureListening()
        probeUnheard()
        autoResumeTick()
        reconcileGroups()
        announceStreams()
        flushQueues()
        pollStatus()
    }

    // MARK: Stan drugiego komputera

    /// Wiersz stanu pod urządzeniem (bateria, CPU, RAM, dysk, czas pracy).
    private(set) var peerStatus: [String: PeerStatus] = [:]
    private var statusPolled: [String: Date] = [:]
    private var statusUnsupported: Set<String> = []
    private var lowBatteryWarned: Set<String> = []

    /// Co 20 s pyta sparowane komputery w sieci o stan; ostrzega o słabej baterii.
    private func pollStatus() {
        let now = Date()
        for device in devices where device.paired {
            // Rozłączony przez drugą stronę, ale w sieci: dalej pytamy (co 20 s), żeby zauważyć ponowne połączenie.
            let probePaused = device.pausedByPeer && device.nearby
            guard device.online || probePaused else {
                peerStatus[device.id] = nil
                continue
            }
            guard !statusUnsupported.contains(device.id), now.timeIntervalSince(statusPolled[device.id] ?? .distantPast) >= 20,
                  let (peer, host, port) = address(of: device) else { continue }
            statusPolled[device.id] = now
            Task {
                do {
                    let status = try await node.status(of: peer, host: host, port: port)
                    // Odpowiedział normalnie — już nas nie rozłącza; jeśli byliśmy rozłączeni tylko przez niego, łączymy się.
                    if remotePausedIDs.remove(device.id) != nil, !autoConnectOff.contains(device.id) { disconnectedIDs.remove(device.id) }
                    peerStatus[device.id] = status
                    if let battery = status.battery, battery < 0.15, !status.charging {
                        if lowBatteryWarned.insert(device.id).inserted {
                            notify(title: String(localized: "\(device.name): słaba bateria"),
                                   body: String(localized: "Zostało \(Int((battery * 100).rounded()))% — podłącz ładowarkę."))
                        }
                    } else if status.charging || (status.battery ?? 1) > 0.2 {
                        lowBatteryWarned.remove(device.id)
                    }
                } catch FerryError.remote(code: "paused", _) {
                    notePausedByPeer(device.id)
                } catch FerryError.remote(code: "unsupported", _) {
                    statusUnsupported.insert(device.id)
                    peerStatus[device.id] = nil
                } catch FerryError.remote(code: _, _) {
                    // Odpowiedział (np. udostępnianie stanu wyłączone) — więc nas nie rozłączył.
                    if remotePausedIDs.remove(device.id) != nil, !autoConnectOff.contains(device.id) { disconnectedIDs.remove(device.id) }
                    peerStatus[device.id] = nil
                } catch {
                    peerStatus[device.id] = nil
                }
            }
        }
    }

    // MARK: Urządzenia po adresie (Tailscale, VPN, inna podsieć)

    /// Jak długo urządzenie osiągnięte po adresie liczy się jako „w sieci”.
    static let reachWindow: TimeInterval = 25
    private var reached: [String: (host: String, port: UInt16, at: Date)] = [:]
    private var probing: Set<String> = []
    private var lastProbe = Date.distantPast

    /// Co 10 s: sparowane urządzenia, których nie słychać w rozgłoszeniach, sprawdzane pod stałym i ostatnim adresem.
    private func probeUnheard() {
        guard Date().timeIntervalSince(lastProbe) >= 10 else { return }
        lastProbe = Date()
        let now = Date()
        for peer in paired {
            if let beacon = beacons[peer.id], now.timeIntervalSince(beacon.seen) < Self.onlineWindow { continue }
            guard !probing.contains(peer.id) else { continue }
            // Wszystkie znane adresy (ręczny, ostatni, przychodzące, rozgłoszenia z innych interfejsów), sprawdzone uzgadnianiem.
            let candidates = node.addresses.candidates(
                for: peer.id, preferred: nil,
                manual: peer.manualHost.map { .init(host: $0, port: peer.manualPort ?? FerryNode.defaultPort) },
                last: peer.lastHost.map { .init(host: $0, port: peer.lastPort ?? FerryNode.defaultPort) }).map { ($0.host, $0.port) }
            guard !candidates.isEmpty else { continue }
            probing.insert(peer.id)
            let node = node
            Task {
                var found: (String, UInt16)?
                for candidate in candidates {
                    if let who = await node.identify(host: candidate.0, port: candidate.1), who.id == peer.id {
                        found = candidate
                        break
                    }
                }
                probing.remove(peer.id)
                if let found {
                    reached[peer.id] = (found.0, found.1, Date())
                } else {
                    for candidate in candidates { node.addresses.noteFailure(peer.id, host: candidate.0, port: candidate.1) }
                }
                paired = store.all
            }
        }
    }

    func recoverAfterWake() {
        node.ensureListening()
        lastProbe = .distantPast
        discovery?.announceNow()
        probeUnheard()
    }

    /// Usuwa stały adres urządzenia (wraca do wykrywania w sieci lokalnej).
    func clearManualAddress(_ device: DeviceItem) {
        store.setManual(id: device.id, host: nil, port: nil)
        reached[device.id] = nil
        paired = store.all
    }

    func refreshNow() {
        discovery?.announceNow()
        paired = store.all
    }

    @ObservationIgnored var addressProvider: () -> [String] = { Discovery.localAddresses() }
    var localAddresses: [String] { addressProvider() }

    /// Rozgłoszenie od razu (np. po zmianie grup).
    func announce() { discovery?.announceNow() }

    func refreshPaired() { paired = store.all }

    // MARK: Parowanie

    func pair(_ device: DeviceItem) {
        guard let host = device.host else { return }
        pair(host: host, port: device.port ?? FerryNode.defaultPort)
    }

    /// „192.168.1.20” albo „192.168.1.20:47800”. Adres już sparowanego urządzenia (np. Tailscale) — tylko zapamiętujemy
    /// go jako stały, bez ponownego parowania.
    func pair(address: String) {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let parts = text.split(separator: ":")
        let port = parts.count == 2 ? UInt16(parts[1]) : nil
        pair(host: String(parts[0]), port: port ?? FerryNode.defaultPort, manual: true)
    }

    private func pair(host: String, port: UInt16, manual: Bool = false) {
        pairingError = nil
        Task {
            do {
                if manual, let known = await node.identify(host: host, port: port) {
                    store.setManual(id: known.id, host: host, port: port)
                    reached[known.id] = (host, port, Date())
                    paired = store.all
                    return
                }
                let peer = try await node.pair(host: host, port: port)
                if manual { store.setManual(id: peer.id, host: host, port: port) }
            } catch FerryError.declined {
                pairingError = nil
            } catch {
                pairingError = error.localizedDescription
            }
            paired = store.all
        }
    }

    /// Decyzja z okienka parowania.
    func answerPairing(_ accept: Bool) {
        if accept { pairingPrompt?.waiting = true } else { pairingPrompt = nil }
        pairingContinuation?.resume(returning: accept)
        pairingContinuation = nil
    }

    /// Zapomina urządzenie i wszystko, co było z nim związane (Sync, wspólna mysz, kolejka, rozłączenie, trwające rozmowy).
    func forget(_ device: DeviceItem) {
        if isSyncing(with: device.id) { setSync(false, with: device) }
        if sharedPeerIDs.contains(device.id) { setSharing(false, with: device.id) }
        disconnectedIDs.remove(device.id)
        remotePausedIDs.remove(device.id)
        autoConnectOff.remove(device.id)
        queue.clear(device.id)
        queueVersion += 1
        peerStatus[device.id] = nil
        node.dropSessions(of: device.id)
        node.addresses.forget(device.id)
        ScreenViewerWindow.close(peerID: device.id)
        store.remove(device.id)
        paired = store.all
    }

    // MARK: Wysyłanie

    func address(of device: DeviceItem) -> (PairedPeer, String, UInt16)? {
        guard let peer = store.peer(device.id), let host = device.host else { return nil }
        return (peer, host, device.port ?? FerryNode.defaultPort)
    }

    func sendFiles(_ urls: [URL], to device: DeviceItem, group: String? = nil) {
        guard !urls.isEmpty else { return }
        // Niesparowane z trybem gościa — wysyłka bez parowania (PROTOCOL 7.4).
        if !device.paired {
            guard device.acceptsGuests, let host = device.host else { return }
            let guest = PairedPeer.guest(id: device.id, name: device.name, platform: device.platform)
            let port = device.port ?? FerryNode.defaultPort
            deviceErrors[device.id] = nil
            Task {
                do {
                    try await node.sendFiles(urls, to: guest, host: host, port: port)
                } catch {
                    deviceErrors[device.id] = describe(error, peerID: device.id)
                }
            }
            return
        }
        // Poza siecią — pliki czekają w kolejce i pójdą, gdy urządzenie się pojawi.
        guard device.online, let (peer, host, port) = address(of: device) else {
            enqueue(urls, for: device)
            return
        }
        deviceErrors[device.id] = nil
        Task {
            do {
                try await node.sendFiles(urls, to: peer, host: host, port: port, group: group)
            } catch FerryError.remote(code: "paused", _) {
                // Druga strona nas rozłączyła: pliki czekają w kolejce, aż ktoś kliknie „Połącz”.
                notePausedByPeer(device.id)
                enqueue(urls, for: device)
            } catch let error as FerryError where error.isTransient {
                // Rozgłoszenie jest, a połączenia nie ma — do kolejki, następna próba za minutę (inaczej pętla).
                queueHold[device.id] = Date().addingTimeInterval(60)
                enqueue(urls, for: device)
            } catch {
                deviceErrors[device.id] = describe(error, peerID: device.id)
            }
        }
    }

    // MARK: Kolejka „wyślij, gdy się pojawi”

    private func enqueue(_ urls: [URL], for device: DeviceItem) {
        guard device.paired else { return }
        let first = queue.items(for: device.id).isEmpty
        queue.add(urls, for: device.id)
        queueVersion += 1
        deviceErrors[device.id] = nil
        if first {
            notify(title: String(localized: "W kolejce do: \(device.name)"), body: String(localized: "Wyślę, gdy komputer pojawi się w sieci."))
        }
    }

    /// „W kolejce: 3 pliki · wyślę, gdy będzie w sieci”; nil = pusto.
    func queuedText(for device: DeviceItem) -> String? {
        _ = queueVersion
        let count = queue.count(for: device.id)
        guard count > 0 else { return nil }
        return String(localized: "W kolejce: \(count) plików · wyślę, gdy będzie w sieci")
    }

    func cancelQueue(_ device: DeviceItem) {
        queue.clear(device.id)
        queueVersion += 1
    }

    /// Urządzenia w sieci — wysyłamy to, co na nie czekało.
    private func flushQueues() {
        for device in devices where device.paired && device.online && !queue.items(for: device.id).isEmpty {
            if let until = queueHold[device.id], Date() < until { continue }
            let urls = queue.take(device.id)
            queueVersion += 1
            if !urls.isEmpty { sendFiles(urls, to: device) }
        }
    }

    func sendClipboard(to device: DeviceItem) {
        guard let content = clipboard.current else {
            deviceErrors[device.id] = String(localized: "Schowek nie zawiera tekstu ani obrazka.")
            return
        }
        send(content, to: device, manual: true)
    }

    private func broadcastClipboard(_ content: ClipboardContent) {
        guard clipboardSync else { return }
        for device in onlinePaired { send(content, to: device, manual: false) }
    }

    private func send(_ content: ClipboardContent, to device: DeviceItem, manual: Bool) {
        guard let (peer, host, port) = address(of: device) else { return }
        busyDevices.insert(device.id)
        Task {
            defer { busyDevices.remove(device.id) }
            do {
                try await node.sendClipboard(content, to: peer, host: host, port: port)
                deviceErrors[device.id] = nil
            } catch FerryError.remote(code: "disabled", _) where !manual {
                // Druga strona ma wyłączony wspólny schowek — przy automatycznym wysyłaniu to nie błąd.
            } catch FerryError.remote(code: "unsupported", _) where !manual {
                // Starsza wersja po drugiej stronie nie zna obrazków — tekst nadal działa.
            } catch FerryError.remote(code: "paused", _) {
                notePausedByPeer(device.id)
            } catch {
                deviceErrors[device.id] = describe(error, peerID: device.id)
            }
        }
    }

    // MARK: Tryb gościa (pliki od niesparowanych, 10 min)

    static let guestDuration: TimeInterval = 600
    let guestGate = GuestGate()
    /// Odświeżane co 5 s (odliczanie w menu).
    private(set) var guestRemaining: TimeInterval = 0

    var guestActive: Bool { guestRemaining > 0 }

    func setGuestMode(_ on: Bool) {
        guestGate.set(on ? Date().addingTimeInterval(Self.guestDuration) : .distantPast)
        guestRemaining = guestGate.remaining
        discovery?.announceNow()
        if on {
            // Odliczanie w menu co sekundę, póki tryb trwa.
            Task {
                while guestGate.active {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guestRemaining = guestGate.remaining
                }
                guestRemaining = 0
                discovery?.announceNow()
            }
        }
    }

    // MARK: Schowek na żądanie (⌃⌥V)

    /// Komputer, z którego wkleja ⌃⌥V: ten ze wspólnej myszy, a jeśli go nie ma — jedyny sparowany w sieci.
    var pasteSource: DeviceItem? {
        let online = onlinePaired
        return sharedPeerIDs.lazy.compactMap { id in online.first { $0.id == id } }.first ?? (online.count == 1 ? online[0] : nil)
    }

    /// ⌃⌥V: pobiera schowek i od razu wkleja w aktywnym oknie.
    func pasteFromRemote() {
        guard let device = pasteSource else {
            NSSound.beep()
            notify(title: String(localized: "Nie wiem, z którego komputera wkleić"),
                   body: String(localized: "⌃⌥V działa, gdy w sieci jest jeden sparowany komputer albo wybrano wspólną mysz."))
            return
        }
        pullClipboard(from: device, paste: true)
    }

    /// Pobiera schowek drugiego komputera do tego; `paste` = od razu wkleja (⌘V).
    func pullClipboard(from device: DeviceItem, paste: Bool) {
        guard let (peer, host, port) = address(of: device) else {
            deviceErrors[device.id] = FerryError.unreachable.localizedDescription
            return
        }
        busyDevices.insert(device.id)
        Task {
            defer { busyDevices.remove(device.id) }
            do {
                let content = try await node.clipboard(of: peer, host: host, port: port)
                clipboard.write(content)
                remember(content, from: device.name)
                lastClipboard = (device.name, Date())
                deviceErrors[device.id] = nil
                if paste { await PasteHotKey.paste() }
            } catch FerryError.remote(code: "disabled", _) {
                report(String(localized: "\(device.name) nie pozwala pobierać schowka (ustawienia Ferry)."), for: device, notifyToo: paste)
            } catch FerryError.remote(code: "paused", _) {
                notePausedByPeer(device.id)
            } catch {
                report(error.localizedDescription, for: device, notifyToo: paste)
            }
        }
    }

    /// Błąd przy urządzeniu; przy skrócie (menu zamknięte) także powiadomienie.
    private func report(_ message: String, for device: DeviceItem, notifyToo: Bool) {
        deviceErrors[device.id] = message
        if notifyToo { notify(title: String(localized: "Schowek z: \(device.name)"), body: message) }
    }

    // MARK: Ekran

    /// Komputer wspólnej myszy, jeśli jest w sieci (adres + układ).
    func sharedTarget(_ id: String) -> SharedMouseController.Target? {
        guard sharedPeerIDs.contains(id), let device = devices.first(where: { $0.id == id }), device.online,
              let (peer, host, port) = address(of: device) else { return nil }
        return (peer, host, port, currentKvmLayout(for: id))
    }

    /// Układy wszystkich komputerów wspólnej myszy, które są teraz w sieci (kolejność = pierwszeństwo przy wspólnej krawędzi).
    var sharedLayouts: [(id: String, layout: KvmLayout)] {
        sharedPeerIDs.compactMap { id in sharedTarget(id).map { (id, $0.layout) } }
    }

    func isSharing(with id: String) -> Bool { sharedPeerIDs.contains(id) }

    /// Włącza / wyłącza wspólną mysz z komputerem; nowy dostaje pierwszą wolną krawędź pulpitu.
    func setSharing(_ on: Bool, with id: String) {
        if on {
            guard !sharedPeerIDs.contains(id) else { return }
            if sharedEdges[id] == nil, kvmLayouts[id] == nil {
                let used = Set(sharedPeerIDs.map { sharedEdge(for: $0) })
                sharedEdges[id] = [ScreenEdge.right, .left, .top, .bottom].first { !used.contains($0) } ?? .right
            }
            sharedPeerIDs.append(id)
        } else {
            sharedPeerIDs.removeAll { $0 == id }
        }
    }

    static var monitorBoxes: [Box] { SharedMouseController.monitors.map(Box.init) }

    /// Krawędź pulpitu dla komputera (bez własnego układu): zapisana albo prawa.
    func sharedEdge(for id: String) -> ScreenEdge {
        kvmLayouts[id]?.edge ?? sharedEdges[id] ?? .right
    }

    /// Inna krawędź całego pulpitu — własny układ ekranów przestaje obowiązywać.
    func setSharedEdge(_ edge: ScreenEdge, for id: String) {
        kvmLayouts[id] = nil
        sharedEdges[id] = edge
        sharedMouse.refreshTarget()
    }

    /// Zapisany układ, jeśli pasuje do obecnych monitorów; inaczej cała krawędź pulpitu (jak przed 1.4).
    func currentKvmLayout(for id: String) -> KvmLayout {
        let monitors = Self.monitorBoxes
        if let saved = kvmLayouts[id], monitors.contains(saved.monitor), !monitors.contains(where: { $0.overlaps(saved.remote) }) {
            return saved
        }
        return KvmLayout.whole(Box(SharedMouseController.desktop), edge: sharedEdges[id] ?? kvmLayouts[id]?.edge ?? .right)
    }

    func hasCustomKvmLayout(for id: String) -> Bool { kvmLayouts[id] != nil && currentKvmLayout(for: id) == kvmLayouts[id] }

    func saveKvmLayout(_ layout: KvmLayout?, for id: String) {
        kvmLayouts[id] = layout
        if let layout { sharedEdges[id] = layout.edge }
        sharedMouse.refreshTarget()
    }

    /// Prostokąty pozostałych komputerów wspólnej myszy (do edytora układu — żeby ich nie zasłaniać).
    func otherSharedRemotes(than id: String) -> [Box] {
        sharedPeerIDs.filter { $0 != id }.map { currentKvmLayout(for: $0).remote }
    }

    /// „Po prawej od monitora głównego” — opis w ustawieniach.
    func kvmLayoutText(for id: String) -> String {
        let layout = currentKvmLayout(for: id)
        let side = switch layout.edge {
        case .left: String(localized: "Po lewej")
        case .right: String(localized: "Po prawej")
        case .top: String(localized: "Nad")
        case .bottom: String(localized: "Pod")
        }
        guard hasCustomKvmLayout(for: id) else { return String(localized: "\(side) od całego pulpitu") }
        if Self.monitorBoxes.count == 1 { return String(localized: "\(side) od ekranu") }
        let isMain = layout.monitor == Box(CGDisplayBounds(CGMainDisplayID()))
        return isMain ? String(localized: "\(side) od monitora głównego") : String(localized: "\(side) od monitora bocznego")
    }

    /// Ekrany drugiego komputera (od 1.8.7 z położeniem) — do edytora układu; nil = nie wiadomo.
    func remoteDisplays(of device: DeviceItem) async -> [DisplayInfo]? {
        guard let (peer, host, port) = address(of: device),
              let list = try? await node.displays(of: peer, host: host, port: port), !list.isEmpty else { return nil }
        return list
    }

    /// Ustawienia wspólnej myszy do wątku przechwytywania.
    func applySharedOptions() {
        sharedMouse.options = SharedMouseTap.Options(speed: sharedSpeed, edgeDelay: sharedEdgeDelay, deadCorners: sharedDeadCorners,
                                                     hotkeys: sharedHotkeys)
    }

    /// Ekran zablokowany / uśpiony: wspólna mysz oddaje kursor w obie strony.
    func returnCursorForLock() {
        sharedMouse.releaseForLock()
        injector.leaveShared()
    }

    /// Włącza nasłuch krawędzi, gdy wybrano komputer (wymaga zgody „Dostępność”).
    func updateSharedMouse() {
        guard !Self.isRunningTests else { return }
        if sharedPeerIDs.isEmpty {
            sharedMouse.stop()
            sharedError = nil
        } else if !sharedMouse.start() {
            sharedError = String(localized: "Wspólna mysz potrzebuje zgody „Dostępność” (Ustawienia systemowe → Prywatność i ochrona).")
        } else {
            sharedError = nil
            sharedMouse.refreshTarget()
        }
    }

    /// Okno z podglądem ekranu drugiego komputera.
    func openScreen(of device: DeviceItem, control: Bool) {
        guard let (peer, host, port) = address(of: device) else {
            deviceErrors[device.id] = FerryError.unreachable.localizedDescription
            return
        }
        deviceErrors[device.id] = nil
        Task {
            do {
                let screen = try await node.openScreen(of: peer, host: host, port: port, settings: ScreenViewerWindow.savedSettings,
                                                       control: control)
                ScreenViewerWindow.show(screen, title: device.name, peerID: device.id)
            } catch FerryError.remote(code: "disabled", _) {
                deviceErrors[device.id] = String(localized: "Na drugim komputerze włącz „Pozwól oglądać ekran” w ustawieniach Ferry.")
            } catch FerryError.remote(code: "paused", _) {
                notePausedByPeer(device.id)
            } catch {
                deviceErrors[device.id] = describe(error, peerID: device.id)
            }
        }
    }

    // MARK: Synchronizacja

    /// Prowadzi strona z mniejszym id (PROTOCOL 6.3).
    func isSyncLeader(with peerID: String) -> Bool { identity.id < peerID }

    // MARK: Foldery synchronizowane (po jednym na komputer)

    func isSyncing(with peerID: String) -> Bool { syncPeerIDs.contains(peerID) }

    func syncState(for peerID: String) -> SyncPeerState { syncStates[peerID] ?? SyncPeerState() }

    func setSync(_ on: Bool, with device: DeviceItem) {
        if on {
            guard !syncPeerIDs.contains(device.id) else { return }
            syncPeerIDs.append(device.id)
            try? FileManager.default.createDirectory(at: syncFolder(for: device.id).root, withIntermediateDirectories: true)
            syncStates[device.id] = SyncPeerState()
        } else {
            syncPeerIDs.removeAll { $0 == device.id }
            syncStates[device.id] = nil
            syncSignatures[device.id] = nil
            // Po ponownym włączeniu pierwsza runda zaczyna od zera (bez starej bazy nic nie jest usuwane).
            try? FileManager.default.removeItem(at: basePath(device.id))
        }
    }

    /// Folder tego komputera: `~/Ferry Sync/<nazwa>` — nazwa ustalona raz (zmiana nazwy komputera nie przenosi plików).
    func syncFolder(for peerID: String) -> SyncFolder {
        if let folder = syncFolders[peerID] { return folder }
        let folder = SyncFolder(root: syncRoot.appending(path: syncFolderName(for: peerID), directoryHint: .isDirectory))
        syncFolders[peerID] = folder
        return folder
    }

    func syncFolderName(for peerID: String) -> String {
        if let name = syncFolderNames[peerID] { return name }
        let deviceName = store.peer(peerID)?.name ?? devices.first { $0.id == peerID }?.name ?? "Komputer"
        return syncFolderName(key: peerID, base: deviceName)
    }

    /// Nazwa folderu w `~/Ferry Sync` dla klucza (komputer albo „group:<id>”), ustalona raz i niepowtarzalna.
    func syncFolderName(key: String, base wanted: String) -> String {
        if let name = syncFolderNames[key] { return name }
        let peerID = key
        var base = FileNames.sanitize(wanted).replacingOccurrences(of: "/", with: " ").trimmingCharacters(in: .whitespaces)
        if base.isEmpty || base.hasPrefix(".") { base = "Komputer" }
        var name = base
        var number = 2
        while syncFolderNames.values.contains(name) {
            name = "\(base) \(number)"
            number += 1
        }
        syncFolderNames[peerID] = name
        defaults.set(syncFolderNames, forKey: "syncFolderNames")
        return name
    }

    /// Do 1.5: jeden komputer i cały `~/Ferry Sync`. Zawartość przenosimy do folderu tego komputera
    /// (ścieżki są względne, więc zapamiętana baza synchronizacji dalej pasuje).
    private func migrateLegacySync() {
        guard let legacy = defaults.string(forKey: "syncPeerID") else { return }
        defaults.removeObject(forKey: "syncPeerID")
        if !syncPeerIDs.contains(legacy) { syncPeerIDs.append(legacy) }
        Self.moveLegacySyncContents(root: syncRoot, into: syncFolder(for: legacy).root)
    }

    /// Wszystko z `root` (poza folderem docelowym i .DS_Store) trafia do `target`; nic nie jest nadpisywane.
    nonisolated static func moveLegacySyncContents(root: URL, into target: URL, fileManager: FileManager = .default) {
        try? fileManager.createDirectory(at: target, withIntermediateDirectories: true)
        let items = (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for item in items where item.lastPathComponent != target.lastPathComponent && item.lastPathComponent != ".DS_Store" {
            let destination = target.appending(path: item.lastPathComponent)
            guard !fileManager.fileExists(atPath: destination.path) else { continue }
            try? fileManager.moveItem(at: item, to: destination)
        }
    }

    func basePath(_ peerID: String) -> URL { supportDirectory.appending(path: "sync-\(peerID).json") }

    func loadBase(_ peerID: String) -> [String: String] {
        guard let data = try? Data(contentsOf: basePath(peerID)),
              let base = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return base
    }

    func saveBase(_ base: [String: String], for peerID: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: base, options: [.sortedKeys]) else { return }
        try? data.write(to: basePath(peerID), options: .atomic)
    }

    /// Co 5 s, dla każdego komputera: zmiana w folderze → prowadzący synchronizuje, druga strona daje znać; prowadzący i tak co 30 s.
    private func syncTick() {
        for peerID in syncPeerIDs { syncTick(peerID) }
        groupSyncTick()
    }

    /// Czy przejrzeć folder teraz: zgłoszona zmiana, pierwszy raz albo dawno — z FSEvents nie trzeba co 5 s.
    /// `requested` — prośba o rundę („Synchronizuj teraz”, szturchnięcie od drugiego komputera): zawsze od razu.
    func shouldScanSync(_ key: String, requested: Bool = false) -> Bool {
        ensureSyncWatcher()
        guard syncWatcher?.isRunning == true else { return true }
        guard requested || syncDirty.contains(key) || Date().timeIntervalSince(syncScannedAt[key] ?? .distantPast) >= Self.syncIdleScan else { return false }
        syncDirty.remove(key)
        syncScannedAt[key] = Date()
        return true
    }

    /// Nasłuch zmian w `~/Ferry Sync` (gdy jest co synchronizować i folder istnieje).
    private func ensureSyncWatcher() {
        let needed = !syncPeerIDs.isEmpty || !syncGroupIDs.isEmpty
        guard needed else {
            syncWatcher?.stop()
            syncWatcher = nil
            return
        }
        guard syncWatcher == nil, FileManager.default.fileExists(atPath: syncRoot.path) else { return }
        syncWatcher = FolderWatcher(root: syncRoot) { [weak self] in
            guard let self else { return }
            // Wszystkie foldery do sprawdzenia (przegląd z pamięcią sum jest tani), od razu, bez czekania na zegar.
            syncDirty.formUnion(syncPeerIDs)
            syncDirty.formUnion(syncGroupIDs.map { "group:\($0)" })
            syncTick()
        }
    }

    private func syncTick(_ peerID: String) {
        guard !syncState(for: peerID).syncing, !syncSigning.contains(peerID),
              let device = devices.first(where: { $0.id == peerID }), device.online,
              shouldScanSync(peerID, requested: syncRequests.contains(peerID)) else { return }
        syncSigning.insert(peerID)
        let folder = syncFolder(for: peerID)
        Task {
            let signature = await folder.backgroundSignature()
            syncSigning.remove(peerID)
            guard syncPeerIDs.contains(peerID), !syncState(for: peerID).syncing,
                  let device = devices.first(where: { $0.id == peerID }), device.online else { return }
            applySyncSignature(signature, peerID: peerID, device: device)
        }
    }

    private func applySyncSignature(_ signature: String, peerID: String, device: DeviceItem) {
        let previous = syncSignatures[peerID]
        let changed = previous != nil && signature != previous
        syncSignatures[peerID] = signature
        if isSyncLeader(with: peerID) {
            if previous == nil || changed || syncRequests.contains(peerID)
                || Date().timeIntervalSince(lastSyncRounds[peerID] ?? .distantPast) > 30 { syncNow(peerID) }
        } else if changed, let (peer, host, port) = address(of: device) {
            Task { try? await node.pokeSync(peer, host: host, port: port) }
        }
    }

    /// Runda ze wszystkimi komputerami.
    func syncNow() {
        for peerID in syncPeerIDs { syncNow(peerID) }
    }

    /// Runda synchronizacji teraz (tylko prowadzący; druga strona prosi go przez poke).
    func syncNow(_ peerID: String) {
        guard syncPeerIDs.contains(peerID), !syncState(for: peerID).syncing, let device = devices.first(where: { $0.id == peerID }) else { return }
        guard isSyncLeader(with: peerID) else {
            if let (peer, host, port) = address(of: device) { Task { try? await node.pokeSync(peer, host: host, port: port) } }
            return
        }
        guard let (peer, host, port) = address(of: device) else { return }
        syncStates[peerID, default: SyncPeerState()].syncing = true
        syncRequests.remove(peerID)
        lastSyncRounds[peerID] = Date()
        let base = loadBase(peerID)
        let folder = syncFolder(for: peerID)
        // Pytanie: przy „Pytaj…” o każdą zmianę moich plików, a zawsze — gdy runda usunęłaby naraz wiele moich plików.
        let askAlways = confirmSyncChanges
        let approval: @Sendable ([SyncAction]) async -> Bool? = { [weak self] actions in
            let deletions = actions.count { if case .deleteLocal = $0 { true } else { false } }
            guard askAlways || deletions >= Self.massDeletion else { return true }
            guard let self else { return nil }
            return await self.syncDecision(for: peerID)
        }
        Task {
            defer { syncStates[peerID]?.syncing = false }
            do {
                let result = try await node.syncRound(with: peer, host: host, port: port, folder: folder, base: base, approval: approval)
                saveBase(result.base, for: peerID)
                syncStates[peerID]?.last = result.report
                syncStates[peerID]?.state = nil
                syncSignatures[peerID] = await folder.backgroundSignature()
            } catch let needs as FerryNode.SyncNeedsApproval {
                askSyncApproval(peerID: peerID, name: device.name, actions: needs.actions)
            } catch FerryError.remote(code: "paused", _) {
                notePausedByPeer(peerID)
                syncStates[peerID]?.state = FerryError.describe("paused")
            } catch FerryError.remote(code: "disabled", _) {
                syncStates[peerID]?.state = String(localized: "Na drugim komputerze wybierz ten komputer do synchronizacji.")
            } catch FerryError.remote(code: "unsupported", _) {
                syncStates[peerID]?.state = String(localized: "Drugi komputer ma starszą wersję Ferry — zaktualizuj go.")
            } catch {
                syncStates[peerID]?.state = error.localizedDescription
            }
        }
    }

    /// Decyzja użytkownika dla zmian od tego komputera, jeśli jeszcze obowiązuje (nil = trzeba zapytać).
    func syncDecision(for peerID: String) -> Bool? {
        guard let decision = syncDecisions[peerID], decision.until > Date() else { return nil }
        return decision.accept
    }

    private var askingSync: Set<String> = []
    /// Tyle usunięć moich plików w jednej rundzie = zawsze pytanie (zabezpieczenie przed masowym usunięciem).
    static let massDeletion = 20

    /// Prowadzący znalazł zmiany nadpisujące/usuwające moje pliki: pytanie (2 min), potem runda z decyzją.
    private func askSyncApproval(peerID: String, name: String, actions: [SyncAction]) {
        guard askingSync.insert(peerID).inserted else { return }
        let names = actions.prefix(3).map { ($0.path as NSString).lastPathComponent }.joined(separator: ", ")
        let more = actions.count > 3 ? String(localized: " i \(actions.count - 3) innych") : ""
        let deletions = actions.count { if case .deleteLocal = $0 { true } else { false } }
        let detail = deletions > 0 ? String(localized: "Zmiana lub usunięcie: \(names)\(more)") : String(localized: "Zmiana: \(names)\(more)")
        syncStates[peerID]?.state = String(localized: "Czekam na Twoją decyzję…")
        Task {
            let accept = await requestApproval(title: String(localized: "\(name) chce zmienić pliki w Ferry Sync"), detail: detail, timeout: 120)
            askingSync.remove(peerID)
            syncDecisions[peerID] = (accept, Date().addingTimeInterval(120))
            syncStates[peerID]?.state = nil
            syncRequests.insert(peerID)
            syncNow(peerID)
        }
    }

    /// Folder komputera albo cały `~/Ferry Sync`.
    func openSyncFolder(_ peerID: String? = nil) {
        let url = peerID.map { syncFolder(for: $0).root } ?? syncRoot
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    // MARK: Historia schowka

    func remember(_ content: ClipboardContent, from: String?) {
        if clipHistory.first?.content == content { return }
        clipHistory.removeAll { $0.content == content }
        clipHistory.insert(ClipItem(content: content, from: from, date: Date()), at: 0)
        if clipHistory.count > Self.historyLimit { clipHistory.removeLast(clipHistory.count - Self.historyLimit) }
    }

    /// Kliknięcie we wpis historii: wraca do schowka (i trafia do drugiego komputera, jeśli schowek jest wspólny).
    func copyFromHistory(_ item: ClipItem) {
        clipboard.write(item.content)
        remember(item.content, from: item.from)
        broadcastClipboard(item.content)
    }

    func clearHistory() {
        clipHistory.removeAll()
    }

    // MARK: Telefon

    /// Plik z telefonu (strona Ferry w przeglądarce) — do historii i powiadomienie.
    func phoneReceived(_ url: URL, size: Int64) {
        history.add(HistoryEntry(id: UUID(), date: Date(), peerID: nil, peerName: String(localized: "Telefon"), incoming: true, files: 1,
                                 bytes: size, paths: [url.path], ok: true, error: nil, seconds: 0))
        historyVersion += 1
        notify(title: String(localized: "Odebrano z telefonu"), body: url.lastPathComponent, reveal: [url])
        if revealReceived { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    // MARK: Przeciąganie przez krawędź (odbiorca)

    /// Pliki przeciągnięte z drugiego komputera dotarły: przycisk wciąż wciśnięty → upuszczenie pod kursorem,
    /// inaczej do Pobranych/Ferry.
    func dropDragged(batch: String, urls: [URL]) {
        guard injector.claimDrag(batch) else { return moveToDownloads(urls) }
        let injector = injector
        DragDropper.shared.begin(urls, press: { injector.pressForDrag() }) { [weak self] dropped in
            if !dropped {
                injector.cancelDrag()
                self?.moveToDownloads(urls)
            }
        }
    }

    private func moveToDownloads(_ urls: [URL]) {
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        var saved: [URL] = []
        for url in urls {
            let target = downloads.appending(path: FileNames.unique(url.lastPathComponent, in: downloads))
            if (try? FileManager.default.moveItem(at: url, to: target)) != nil { saved.append(target) }
        }
        guard !saved.isEmpty else { return }
        notify(title: String(localized: "Przeciągnięte pliki zapisane"),
               body: saved.map(\.lastPathComponent).joined(separator: ", ") + " → " + String(localized: "Pobrane/Ferry"), reveal: saved)
    }

    /// Foldery tymczasowe przeciągania starsze niż dzień (Finder kopiuje po upuszczeniu — nie kasujemy od razu).
    private static func cleanupDragFolders() {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: FerryNode.dragRoot, includingPropertiesForKeys: [.creationDateKey]) else { return }
        for dir in dirs {
            let created = (try? dir.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if Date().timeIntervalSince(created) > 86400 { try? fm.removeItem(at: dir) }
        }
    }

    func openDownloads() {
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        NSWorkspace.shared.open(downloads)
    }

    func reveal(_ transfer: Transfer) {
        let existing = transfer.urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        if existing.isEmpty { openDownloads() } else { NSWorkspace.shared.activateFileViewerSelecting(existing) }
    }

    // MARK: Historia przesyłania

    /// Zmienia się przy każdym wpisie (odświeża okno historii).
    private(set) var historyVersion = 0

    func clearHistoryLog() {
        history.clear()
        historyVersion += 1
    }

    func canResend(_ entry: HistoryEntry) -> Bool {
        !entry.incoming && entry.peerID.flatMap { store.peer($0) } != nil
    }

    /// „Wyślij ponownie” — tylko wysłane, gdy pliki jeszcze istnieją, a urządzenie jest sparowane. Zwraca błąd do pokazania.
    func resend(_ entry: HistoryEntry) -> String? {
        let urls = entry.urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !urls.isEmpty else { return String(localized: "Tych plików już nie ma.") }
        guard let device = devices.first(where: { $0.id == entry.peerID && $0.paired }) else {
            return String(localized: "To urządzenie nie jest już sparowane.")
        }
        sendFiles(urls, to: device)
        return nil
    }

    func reveal(_ entry: HistoryEntry) {
        let existing = entry.urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        if !existing.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(existing) } else if entry.incoming { openDownloads() }
    }

    func clearFinishedTransfers() {
        transfers.removeAll { $0.state != .running }
    }

    // MARK: Zgody („Akceptuj” / „Odrzuć”)

    static let approvalCategory = "ferry-approval"
    private(set) var approvals: [ApprovalRequest] = []
    private var approvalWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    /// Decyzja dla zmian Ferry Sync od danego komputera obowiązuje przez chwilę (cała runda = jedno pytanie).
    private var syncDecisions: [String: (accept: Bool, until: Date)] = [:]

    /// Pyta użytkownika (pasek w oknie i menu + powiadomienie z przyciskami). Brak odpowiedzi w `timeout` = odmowa.
    func requestApproval(title: String, detail: String, timeout: TimeInterval) async -> Bool {
        let request = ApprovalRequest(id: UUID(), title: title, detail: detail, deadline: Date().addingTimeInterval(timeout))
        approvals.append(request)
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = detail
        content.categoryIdentifier = Self.approvalCategory
        content.userInfo = ["approval": request.id.uuidString]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: request.id.uuidString, content: content, trigger: nil)) { _ in }
        NSApp.requestUserAttention(.criticalRequest)
        // Bez zgody na powiadomienia prośba byłaby niewidoczna — pokazujemy okno Ferry z paskiem „Akceptuj / Odrzuć”.
        Task { [weak self] in
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            guard settings.authorizationStatus != .authorized, let self, self.approvals.contains(where: { $0.id == request.id }) else { return }
            MainWindow.show(model: self)
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            self?.answerApproval(request.id, accept: false)
        }
        return await withCheckedContinuation { approvalWaiters[request.id] = $0 }
    }

    func answerApproval(_ id: UUID, accept: Bool) {
        approvals.removeAll { $0.id == id }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id.uuidString])
        approvalWaiters.removeValue(forKey: id)?.resume(returning: accept)
    }

    func notify(title: String, body: String, reveal: [URL] = []) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.userInfo = ["reveal": reveal.map(\.path)]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

extension FerryModel: FerryNodeDelegate {
    func node(_ node: FerryNode, allowsSessionFrom peerID: String) -> Bool {
        switch Self.sessionDecision(disconnected: disconnectedIDs.contains(peerID), pausedByPeer: remotePausedIDs.contains(peerID),
                                    autoConnectOff: autoConnectOff.contains(peerID)) {
        case .allow: return true
        case .refuse: return false
        case .reconnect:
            remotePausedIDs.remove(peerID)
            disconnectedIDs.remove(peerID)
            refreshNow()
            return true
        }
    }

    func node(_ node: FerryNode, peer peerID: String, pausedUs: Bool, reason: String?) {
        if pausedUs {
            if reason == "quit" { peerQuitIDs.insert(peerID) } else { peerQuitIDs.remove(peerID) }
            notePausedByPeer(peerID)
        } else {
            remotePausedIDs.remove(peerID)
            peerQuitIDs.remove(peerID)
            // „Połącz” po drugiej stronie — zawsze; jej start z łączeniem automatycznym — jeśli tutaj też jest włączone.
            if Self.resumeConnects(reason: reason, autoConnectOff: autoConnectOff.contains(peerID)) {
                disconnectedIDs.remove(peerID)
                refreshNow()
            }
        }
    }

    func node(_ node: FerryNode, approveFiles count: Int, bytes: Int64, from peer: PairedPeer, timeout: TimeInterval) async -> Bool {
        guard confirmIncomingFiles else { return true }
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return await requestApproval(title: String(localized: "\(peer.name) chce wysłać pliki"),
                                     detail: String(localized: "Plików: \(count) · \(size)"), timeout: timeout)
    }

    func node(_ node: FerryNode, approveSyncChange path: String, deletion: Bool, from peer: PairedPeer, timeout: TimeInterval) async -> Bool {
        guard confirmSyncChanges else { return true }
        if let decision = syncDecisions[peer.id], decision.until > Date() { return decision.accept }
        let accept = await requestApproval(title: String(localized: "\(peer.name) chce zmienić pliki w Ferry Sync"),
                                           detail: deletion ? String(localized: "Usunięcie: \(path)") : String(localized: "Zmiana: \(path)"),
                                           timeout: timeout - 5)
        // Jedna decyzja na całą rundę synchronizacji (kolejne pliki od razu).
        syncDecisions[peer.id] = (accept, Date().addingTimeInterval(120))
        return accept
    }

    func node(_ node: FerryNode, confirmPairingWith peer: Hello, code: String, incoming: Bool) async -> Bool {
        pairingContinuation?.resume(returning: false)
        pairingPrompt = PairingPrompt(id: peer.id, name: peer.name, platform: peer.platform, code: code, incoming: incoming)
        PairingWindow.show(model: self)
        if incoming {
            notify(title: String(localized: "Parowanie: \(peer.name)"),
                   body: String(localized: "Kod: \(FerryCrypto.formatCode(code)). Sprawdź, czy na drugim komputerze widać ten sam."))
        }
        return await withCheckedContinuation { pairingContinuation = $0 }
    }

    func node(_ node: FerryNode, pairingEndedWith peerID: String) {
        guard pairingPrompt?.id == peerID else { return }
        pairingContinuation?.resume(returning: false)
        pairingContinuation = nil
        pairingPrompt = nil
        PairingWindow.close()
    }

    func node(_ node: FerryNode, joinedGroup group: String, peer: PairedPeer, incoming: Bool) {
        groupJoined(group, peer: peer, incoming: incoming)
    }

    func node(_ node: FerryNode, groupPINFailed group: String, locked: Bool) {
        groupFailed(group, locked: locked)
    }

    func node(_ node: FerryNode, peer peerID: String, leftGroup group: String) {
        peerLeftGroup(peerID, group: group)
    }

    func node(_ node: FerryNode, groupSyncFolder group: String, for peer: PairedPeer) -> SyncFolder? {
        groupSyncFolder(group, for: peer)
    }

    func node(_ node: FerryNode, groupSyncPokedBy peer: PairedPeer, group: String) {
        groupSyncPoked(by: peer, group: group)
    }

    func node(_ node: FerryNode, didPair peer: PairedPeer) {
        paired = store.all
        pairingError = nil
    }

    func node(_ node: FerryNode, receivedClipboard content: ClipboardContent, from peer: PairedPeer) -> Bool {
        guard clipboardSync else { return false }
        clipboard.write(content)
        remember(content, from: peer.name)
        lastClipboard = (peer.name, Date())
        return true
    }

    func nodeAcceptsFiles(_ node: FerryNode) -> Bool { receiveFiles }

    func nodeStatus(_ node: FerryNode) -> PeerStatus? { shareStatus ? SystemStatus.read() : nil }

    func nodeClipboardForPull(_ node: FerryNode) -> ClipboardPull {
        guard allowClipboardPull else { return .disabled }
        return clipboard.current.map { .content($0) } ?? .empty
    }

    func node(_ node: FerryNode, syncFolderFor peer: PairedPeer) -> SyncFolder? {
        syncPeerIDs.contains(peer.id) ? syncFolder(for: peer.id) : nil
    }

    func node(_ node: FerryNode, remoteAccessFor peer: PairedPeer) -> RemoteAccess? {
        // Grupy: nadawanie ekranu grupie pozwala członkom oglądać, „pozwól sterować” — oglądać i sterować (PROTOCOL 9.8).
        let group = Self.groupAccess(peerGroups: store.peer(peer.id)?.groupIDs ?? [], streaming: streamingGroupIDs,
                                     control: Set(groupControlIDs))
        return RemoteAccess(view: (allowScreenView || group.view) && RemotePermissions.canCaptureScreen,
                            control: (allowControl || group.control) && RemotePermissions.canControl,
                            source: capturer, sink: injector, sharedBusy: sharedMouse.isBusy)
    }

    func node(_ node: FerryNode, peer peerID: String, groupStream group: String, on: Bool) {
        groupStreamChanged(group, peerID: peerID, on: on)
    }

    func node(_ node: FerryNode, remoteSession peer: PairedPeer, kind: RemoteKind, active: Bool) {
        // Sterowany wspólną myszą drugiego komputera — własna wspólna mysz wstrzymana (nie przejmie kursora z powrotem).
        if kind == .shared {
            sharedIncoming = max(0, sharedIncoming + (active ? 1 : -1))
            sharedMouse.suspended = sharedIncoming > 0
        }
        if active {
            remoteViewers.append(peer.name)
            notify(title: kind == .screen ? String(localized: "\(peer.name) ogląda ten ekran") : String(localized: "\(peer.name) steruje tym Makiem"),
                   body: String(localized: "Możesz to wyłączyć w ustawieniach Ferry."))
        } else if let index = remoteViewers.firstIndex(of: peer.name) {
            remoteViewers.remove(at: index)
        }
    }

    func node(_ node: FerryNode, dragReceived batch: String, urls: [URL]) {
        dropDragged(batch: batch, urls: urls)
    }

    func node(_ node: FerryNode, syncPokedBy peer: PairedPeer) {
        guard syncPeerIDs.contains(peer.id) else { return }
        syncRequests.insert(peer.id)
        syncNow(peer.id)
    }

    func node(_ node: FerryNode, transfer update: TransferUpdate) {
        var transfer = transfers.first { $0.id == update.id }
            ?? Transfer(id: update.id, peerName: update.peerName, incoming: update.direction == .incoming)
        if transfer.peerID == nil { transfer.peerID = update.peerID }
        if transfer.groupID == nil { transfer.groupID = update.groupID }
        switch update.phase {
        case let .started(files, bytes):
            transfer.files = files
            transfer.totalBytes = bytes
            if !update.urls.isEmpty { transfer.urls = update.urls }
        case let .progress(bytes):
            transfer.update(bytes: bytes)
        case let .retrying(attempt):
            transfer.retry = attempt
        case let .finished(urls):
            transfer.state = .done
            transfer.urls = urls
            transfer.doneBytes = transfer.totalBytes
            if transfer.incoming {
                notify(title: String(localized: "Odebrano z: \(transfer.peerName)"),
                       body: urls.map(\.lastPathComponent).joined(separator: ", "), reveal: urls)
                if revealReceived { NSWorkspace.shared.activateFileViewerSelecting(urls) }
            }
        case let .failed(message):
            transfer.state = .failed(message)
        }
        switch update.phase {
        case .finished, .failed:
            var ok = true
            var message: String?
            if case let .failed(text) = transfer.state {
                ok = false
                message = text
            }
            history.add(HistoryEntry(id: transfer.id, date: Date(), peerID: transfer.peerID, peerName: transfer.peerName,
                                     incoming: transfer.incoming, files: transfer.files, bytes: transfer.totalBytes,
                                     paths: transfer.urls.map(\.path), ok: ok, error: message, seconds: Date().timeIntervalSince(transfer.date),
                                     groupID: transfer.groupID))
            historyVersion += 1
        default:
            break
        }
        if let index = transfers.firstIndex(where: { $0.id == transfer.id }) {
            transfers[index] = transfer
        } else {
            transfers.insert(transfer, at: 0)
            if transfers.count > 8 { transfers.removeLast(transfers.count - 8) }
        }
    }
}
