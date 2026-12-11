import Foundation

/// Stan komputera (PROTOCOL 7.1): bateria, procesor, pamięć, dysk, czas pracy.
struct PeerStatus: Equatable, Sendable {
    /// 0…1; nil = komputer bez baterii.
    var battery: Double?
    var charging = false
    var cpu: Double = 0
    var ram: Double = 0
    var diskFree: Int64 = 0
    var diskTotal: Int64 = 0
    /// Sekundy od uruchomienia.
    var uptime: Double = 0

    var json: [String: Any] {
        var json: [String: Any] = ["t": "status", "charging": charging, "cpu": Self.round(cpu), "ram": Self.round(ram),
                                   "diskFree": diskFree, "diskTotal": diskTotal, "uptime": uptime.rounded()]
        if let battery { json["battery"] = Self.round(battery) }
        return json
    }

    init(battery: Double? = nil, charging: Bool = false, cpu: Double = 0, ram: Double = 0, diskFree: Int64 = 0, diskTotal: Int64 = 0,
         uptime: Double = 0) {
        self.battery = battery
        self.charging = charging
        self.cpu = cpu
        self.ram = ram
        self.diskFree = diskFree
        self.diskTotal = diskTotal
        self.uptime = uptime
    }

    init(json: [String: Any]) {
        func number(_ key: String) -> Double? { (json[key] as? NSNumber)?.doubleValue }
        battery = number("battery").map { min(max($0, 0), 1) }
        charging = json["charging"] as? Bool ?? false
        cpu = min(max(number("cpu") ?? 0, 0), 1)
        ram = min(max(number("ram") ?? 0, 0), 1)
        diskFree = max(0, (json["diskFree"] as? NSNumber)?.int64Value ?? 0)
        diskTotal = max(0, (json["diskTotal"] as? NSNumber)?.int64Value ?? 0)
        uptime = max(0, number("uptime") ?? 0)
    }

    private static func round(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }

    /// „⚡82% · CPU 12% · RAM 61% · 120 GB wolne · 3 dni” — wiersz pod urządzeniem.
    var summary: String {
        var parts: [String] = []
        if let battery { parts.append("\(charging ? "⚡" : "")\(Int((battery * 100).rounded()))%") }
        parts.append("CPU \(Int((cpu * 100).rounded()))%")
        parts.append("RAM \(Int((ram * 100).rounded()))%")
        if diskTotal > 0 {
            parts.append(String(localized: "\(ByteCountFormatter.string(fromByteCount: diskFree, countStyle: .file)) wolne"))
        }
        parts.append(Self.describeUptime(uptime))
        return parts.joined(separator: " · ")
    }

    static func describeUptime(_ seconds: Double) -> String {
        switch seconds {
        case ..<3600: return String(localized: "\(max(1, Int(seconds / 60))) min")
        case ..<86400: return String(localized: "\(Int(seconds / 3600)) h")
        default:
            let days = Int(seconds / 86400)
            return days == 1 ? String(localized: "1 dzień") : String(localized: "\(days) dni")
        }
    }
}

extension FerryNode {
    /// Odpowiada na `status`; zwraca true, jeśli to była ta wiadomość. Rozmowa trwa dalej.
    func serveStatus(_ type: String, session: Session) async throws -> Bool {
        guard type == "status" else { return false }
        let status = await MainActor.run { delegate?.nodeStatus(self) }
        try await session.channel.send(status?.json ?? ["t": "error", "code": "disabled"])
        return true
    }

    /// Pyta drugi komputer o stan. Starsza wersja bez `status` → `unsupported`.
    func status(of peer: PairedPeer, host: String, port: UInt16) async throws -> PeerStatus {
        let session = try await openSession(to: peer, host: host, port: port)
        defer { session.channel.close() }
        guard session.has(Caps.status) else { throw FerryError.remote(code: "unsupported", message: nil) }
        session.channel.channel.setTimeout(10)
        try await session.channel.send(["t": "status"])
        let reply = try await session.channel.expect("status")
        try? await session.channel.send(["t": "bye"])
        return PeerStatus(json: reply)
    }

    /// Daje znać drugiej stronie, że ją rozłączyliśmy (`pause`) albo połączyliśmy z powrotem (`resume`) — PROTOCOL 8.5.
    func notifyPause(_ paused: Bool, to peer: PairedPeer, host: String, port: UInt16, reason: String? = nil) async throws {
        let session = try await openSession(to: peer, host: host, port: port)
        defer { session.channel.close() }
        guard session.has(Caps.pause) else { return }
        session.channel.channel.setTimeout(10)
        var message: [String: Any] = ["t": paused ? "pause" : "resume"]
        if let reason { message["reason"] = reason }
        try await session.channel.send(message)
        _ = try await session.channel.expect("ok")
        try? await session.channel.send(["t": "bye"])
    }
}
