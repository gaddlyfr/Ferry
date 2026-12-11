import Foundation

/// Kulka w oknie „Sieć”: ten Mac, drugi komputer, wspólny folder albo plik.
struct GraphNode: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case me
        case device(platform: String, online: Bool, paired: Bool)
        /// Wspólny folder (`~/Ferry Sync`) i jego podfoldery.
        case folder(top: Bool)
        case syncFile
        case received
        case sent
        /// Grupa połączeń (PROTOCOL 9) — połączona z tym Makiem i ze wszystkimi członkami.
        case group(locked: Bool)
    }

    let id: String
    var kind: Kind
    var label: String
    var url: URL?
    var size: Int64 = 0
    /// Urządzenie, do którego kulka należy (plik z historii, wspólny folder).
    var deviceID: String?
    var date: Date?
    /// Podfolder wspólnego folderu: ile plików ma w środku (cały podfolder = jedna kulka).
    var itemCount = 0
    /// Grupa, do której kulka należy (przesyłka albo folder grupy) — wtedy ma kolor grupy.
    var groupID: String?

    var isFile: Bool {
        switch kind {
        case .syncFile, .received, .sent: true
        default: false
        }
    }
}

/// Połączenie dwóch kulek; `length` — długość sprężyny w układzie sił.
struct GraphLink: Equatable, Sendable {
    let a: Int
    let b: Int
    var length: Float
}

/// Graf sieci: ten Mac w środku, komputery wokół, przy każdym jego pliki (wspólny folder, odebrane, wysłane).
struct NetworkGraph: Equatable, Sendable {
    struct SyncFile: Equatable, Sendable {
        let path: String
        let size: Int64
    }

    /// Folder Ferry Sync jednego komputera (`~/Ferry Sync/<nazwa>`) z listą plików.
    struct SyncFolderInfo: Equatable, Sendable {
        let deviceID: String
        let name: String
        let root: URL
        let files: [SyncFile]
        /// Wspólny folder grupy (wisi przy kulce grupy, nie przy komputerze).
        var groupID: String?
    }

    /// Grupa połączeń z członkami (id komputerów, bez tego Maca).
    struct GroupInfo: Equatable, Sendable {
        let id: String
        let name: String
        let memberIDs: [String]
        var locked = false
    }

    static let syncFileLimit = 400
    static let historyPerDevice = 40

    private(set) var nodes: [GraphNode] = []
    private(set) var links: [GraphLink] = []
    /// Widoczne komputery po kolei — każdy ma swój kolor, a jego pliki ten sam.
    private(set) var deviceIDs: [String] = []

    /// Kolor z palety na stałe przypisany komputerowi (zapamiętany) — nowy komputer w sieci nie przestawia innych.
    private(set) var colorSlots: [String: Int] = [:]

    func colorSlot(of deviceID: String?) -> Int? { deviceID.flatMap { colorSlots[$0] } }

    /// Komputery poza siecią — one i wszystko, co do nich należy (pliki, folder), są szare.
    private(set) var offline: Set<String> = []

    func isOffline(_ deviceID: String?) -> Bool { deviceID.map(offline.contains) ?? false }

    /// Kolory wybrane przez użytkownika (id komputera → 0xRRGGBB); reszta z palety wg kolejności.
    private(set) var customColors: [String: Int] = [:]

    var fileCount: Int { nodes.count { $0.isFile } }
    var deviceCount: Int { nodes.count { if case .device = $0.kind { true } else { false } } }
    var groupCount: Int { nodes.count { if case .group = $0.kind { true } else { false } } }

    func index(of id: String) -> Int? { nodes.firstIndex { $0.id == id } }

    @discardableResult
    private mutating func add(_ node: GraphNode, linkedTo parent: Int?, length: Float) -> Int {
        nodes.append(node)
        let index = nodes.count - 1
        if let parent { links.append(GraphLink(a: parent, b: index, length: length)) }
        return index
    }

    /// Rodzic węzła = drugi koniec pierwszego połączenia do węzła dodanego wcześniej (układ startowy kładzie dziecko obok).
    func parent(of index: Int) -> Int? {
        for link in links {
            if link.b == index, link.a < index { return link.a }
            if link.a == index, link.b < index { return link.b }
        }
        return nil
    }

    private static func byName(_ a: DeviceItem, _ b: DeviceItem) -> Bool {
        let order = a.name.localizedStandardCompare(b.name)
        return order == .orderedSame ? a.id < b.id : order == .orderedAscending
    }

    static func build(meName: String, devices: [DeviceItem], syncFolders: [SyncFolderInfo],
                      history: [HistoryEntry], groups: [GroupInfo] = [], showSync: Bool = true, showHistory: Bool = true,
                      showGroups: Bool = true,
                      customColors: [String: Int] = [:], colorSlots: [String: Int] = [:]) -> NetworkGraph {
        var graph = NetworkGraph()
        graph.customColors = customColors
        graph.colorSlots = colorSlots
        let me = graph.add(GraphNode(id: "me", kind: .me, label: meName), linkedTo: nil, length: 0)
        // Sparowane zawsze, niesparowane tylko w sieci; kolejność stała (po nazwie), żeby układ nie skakał.
        let visible = devices.filter { $0.paired || $0.online }.sorted(by: Self.byName)
        var deviceIndex: [String: Int] = [:]
        graph.deviceIDs = visible.map(\.id)
        graph.offline = Set(visible.filter { !$0.online }.map(\.id))
        for device in visible {
            deviceIndex[device.id] = graph.add(GraphNode(id: "dev:" + device.id,
                                                         kind: .device(platform: device.platform, online: device.online, paired: device.paired),
                                                         label: device.name, deviceID: device.id), linkedTo: me, length: 70)
        }

        var groupIndex: [String: Int] = [:]
        if showGroups {
            // Grupa wisi między tym Makiem a swoimi członkami (jak wspólny folder między dwoma komputerami).
            for info in groups.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
                let group = graph.add(GraphNode(id: "group:" + info.id, kind: .group(locked: info.locked), label: info.name,
                                                itemCount: info.memberIDs.count + 1, groupID: info.id), linkedTo: me, length: 50)
                groupIndex[info.id] = group
                for member in info.memberIDs {
                    guard let device = deviceIndex[member] else { continue }
                    graph.links.append(GraphLink(a: device, b: group, length: 50))
                }
            }
        }

        if showSync {
            // Każdy wspólny folder wisi między tym Makiem a swoim komputerem.
            for info in syncFolders.sorted(by: { $0.deviceID < $1.deviceID }) {
                let folder: Int
                let dev: String
                let owner: String?
                if let groupID = info.groupID {
                    // Folder grupy przy kulce grupy (gdy grupy są widoczne).
                    guard let group = groupIndex[groupID] else { continue }
                    dev = "group-" + groupID
                    owner = nil
                    folder = graph.add(GraphNode(id: "sync:" + dev, kind: .folder(top: true), label: "Ferry Sync/" + info.name, url: info.root,
                                                 groupID: groupID), linkedTo: group, length: 35)
                } else {
                    guard let device = deviceIndex[info.deviceID] else { continue }
                    dev = info.deviceID
                    owner = dev
                    folder = graph.add(GraphNode(id: "sync:" + dev, kind: .folder(top: true), label: "Ferry Sync/" + info.name, url: info.root, deviceID: dev),
                                       linkedTo: me, length: 45)
                    graph.links.append(GraphLink(a: device, b: folder, length: 45))
                }
                let groupOfFolder = info.groupID
                // Jedna kulka = jeden element na wierzchu folderu: plik albo cały podfolder (z liczbą plików i rozmiarem),
                // zamiast kulki na każdy plik w środku.
                var subfolders: [String: (count: Int, size: Int64)] = [:]
                var topFiles: [SyncFile] = []
                for file in info.files {
                    let parts = file.path.split(separator: "/", maxSplits: 1).map(String.init)
                    if parts.count > 1 {
                        subfolders[parts[0], default: (0, 0)].count += 1
                        subfolders[parts[0], default: (0, 0)].size += file.size
                    } else {
                        topFiles.append(file)
                    }
                }
                var added = 0
                for (name, content) in subfolders.sorted(by: { $0.key.localizedStandardCompare($1.key) == .orderedAscending }) {
                    guard added < syncFileLimit else { break }
                    added += 1
                    graph.add(GraphNode(id: "sync:\(dev)/\(name)", kind: .folder(top: false), label: name, url: info.root.appending(path: name),
                                        size: content.size, deviceID: owner, itemCount: content.count, groupID: groupOfFolder),
                              linkedTo: folder, length: 16)
                }
                for file in topFiles.sorted(by: { $0.path.localizedStandardCompare($1.path) == .orderedAscending }) {
                    guard added < syncFileLimit else { break }
                    added += 1
                    graph.add(GraphNode(id: "syncf:\(dev):\(file.path)", kind: .syncFile, label: file.path,
                                        url: info.root.appending(path: file.path), size: file.size, deviceID: owner, groupID: groupOfFolder),
                              linkedTo: folder, length: 11)
                }
            }
        }

        if showHistory {
            var seen: Set<String> = []
            var counts: [String: Int] = [:]
            for entry in history.sorted(by: { $0.date > $1.date }) where entry.ok {
                guard let peerID = entry.peerID else { continue }
                // Przesyłka w grupie: przy kulce grupy (ta sama paczka do kilku członków = jedna kulka na plik).
                if let groupID = entry.groupID, let group = groupIndex[groupID] {
                    for path in entry.paths {
                        let id = (entry.incoming ? "gin:" : "gout:") + groupID + ":" + path
                        guard counts["group:" + groupID, default: 0] < historyPerDevice, seen.insert(id).inserted else { continue }
                        counts["group:" + groupID, default: 0] += 1
                        let url = URL(fileURLWithPath: path)
                        graph.add(GraphNode(id: id, kind: entry.incoming ? .received : .sent, label: url.lastPathComponent, url: url,
                                            deviceID: entry.incoming ? peerID : nil, date: entry.date, groupID: groupID),
                                  linkedTo: group, length: 13)
                    }
                    continue
                }
                // Cała sieć „z pamięci”: komputer znany tylko z historii (np. usunięty z parowania) też jest — na szaro.
                let device = deviceIndex[peerID] ?? {
                    let index = graph.add(GraphNode(id: "dev:" + peerID, kind: .device(platform: "", online: false, paired: false),
                                                    label: entry.peerName, deviceID: peerID), linkedTo: me, length: 70)
                    deviceIndex[peerID] = index
                    graph.deviceIDs.append(peerID)
                    graph.offline.insert(peerID)
                    return index
                }()
                for path in entry.paths {
                    let id = (entry.incoming ? "in:" : "out:") + peerID + ":" + path
                    guard counts[peerID, default: 0] < historyPerDevice, seen.insert(id).inserted else { continue }
                    counts[peerID, default: 0] += 1
                    let url = URL(fileURLWithPath: path)
                    graph.add(GraphNode(id: id, kind: entry.incoming ? .received : .sent, label: url.lastPathComponent, url: url,
                                        deviceID: peerID, date: entry.date), linkedTo: device, length: 13)
                }
            }
        }
        // Komputery bez przypisanego koloru: najniższy wolny numer palety (po kolei).
        for id in graph.deviceIDs where graph.colorSlots[id] == nil {
            let used = Set(graph.colorSlots.values)
            graph.colorSlots[id] = (0...).first { !used.contains($0) }
        }
        return graph
    }
}
