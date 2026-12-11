import Darwin
import Foundation

/// Grupa ogłaszana w rozgłoszeniu (PROTOCOL 9) — bez PIN-u.
struct AdvertisedGroup: Equatable, Hashable, Sendable {
    var id: String
    var name: String
}

/// Usłyszane urządzenie.
struct Beacon: Equatable, Sendable {
    var id: String
    var name: String
    var platform: String
    var host: String
    var port: UInt16
    var seen: Date
    /// Tryb gościa włączony (PROTOCOL 7.4) — można wysłać pliki bez parowania.
    var guest = false
    /// Grupy, do których należy (PROTOCOL 9; puste u starszych wersji i Windows).
    var groups: [AdvertisedGroup] = []

    static let maxGroups = 8

    /// `{"ferry":1,"id":…,"name":…,"platform":…,"port":…}` (PROTOCOL 1).
    static func parse(_ data: Data, host: String, now: Date = Date()) -> Beacon? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], (json["ferry"] as? Int) == 1,
              let id = json["id"] as? String, !id.isEmpty, id.count <= 64,
              let port = json["port"] as? Int, (1...65535).contains(port) else { return nil }
        let groups: [AdvertisedGroup] = (json["groups"] as? [Any] ?? []).prefix(maxGroups).compactMap { item in
            guard let entry = item as? [String: Any], let id = entry["id"] as? String, !id.isEmpty, id.count <= 64 else { return nil }
            return AdvertisedGroup(id: id.lowercased(), name: FerryGroup.cleanName(entry["name"] as? String ?? "?"))
        }
        return Beacon(id: id.lowercased(), name: String((json["name"] as? String ?? "?").prefix(64)),
                      platform: (json["platform"] as? String) == "windows" ? "windows" : "mac",
                      host: host, port: UInt16(port), seen: now, guest: json["guest"] as? Bool ?? false, groups: groups)
    }

    /// `guest` — pole tylko, gdy tryb gościa jest włączony (inaczej rozgłoszenie jak w 1.0); `groups` — tylko, gdy niepuste.
    static func payload(identity: LocalIdentity, port: UInt16, guest: Bool = false, groups: [AdvertisedGroup] = []) -> Data {
        var json: [String: Any] = ["ferry": 1, "id": identity.id, "name": identity.name, "platform": identity.platform, "port": Int(port)]
        if guest { json["guest"] = true }
        // Rozgłoszenie mieści się w jednym pakiecie bez dzielenia (≤ 1200 bajtów) — nadmiarowe grupy pomijane.
        var list = Array(groups.prefix(maxGroups))
        while !list.isEmpty {
            json["groups"] = list.map { ["id": $0.id, "name": $0.name] }
            if let data = try? JSONSerialization.data(withJSONObject: json), data.count <= 1200 { return data }
            list.removeLast()
        }
        json["groups"] = nil
        return (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
    }
}

/// Rozgłoszenia UDP na porcie 47801 (wysyłanie co 5 s + nasłuch).
final class Discovery: @unchecked Sendable {
    static let defaultPort: UInt16 = 47801
    static let interval: TimeInterval = 5

    private let identity: LocalIdentity
    private let tcpPort: UInt16
    private let udpPort: UInt16
    private let onBeacon: @Sendable (Beacon) -> Void
    private var socketFD: Int32 = -1
    private var timer: DispatchSourceTimer?
    private var readSource: DispatchSourceRead?
    private let queue = DispatchQueue(label: "ferry.discovery")
    /// Tryb gościa włączony — rozgłaszany, żeby niesparowane urządzenia mogły wysłać pliki.
    var guest: (@Sendable () -> Bool)?
    /// Grupy tego komputera (PROTOCOL 9).
    var groups: (@Sendable () -> [AdvertisedGroup])?

    init(identity: LocalIdentity, tcpPort: UInt16, udpPort: UInt16 = Discovery.defaultPort, onBeacon: @escaping @Sendable (Beacon) -> Void) {
        self.identity = identity
        self.tcpPort = tcpPort
        self.udpPort = udpPort
        self.onBeacon = onBeacon
    }

    func start() {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = udpPort.bigEndian
        address.sin_addr = in_addr(s_addr: INADDR_ANY)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { close(fd); return }
        socketFD = fd

        let read = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        read.setEventHandler { [weak self] in self?.receive() }
        read.resume()
        readSource = read

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: Self.interval)
        timer.setEventHandler { [weak self] in self?.announce() }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
        readSource?.cancel()
        readSource = nil
        if socketFD >= 0 { close(socketFD) }
        socketFD = -1
    }

    /// Wysyła rozgłoszenie od razu (np. po zmianie sieci).
    func announceNow() {
        queue.async { [weak self] in self?.announce() }
    }

    private func announce() {
        guard socketFD >= 0 else { return }
        let payload = Beacon.payload(identity: identity, port: tcpPort, guest: guest?() ?? false,
                                     groups: groups?() ?? [])
        for target in Set(["255.255.255.255"] + Self.broadcastAddresses()) {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = udpPort.bigEndian
            inet_pton(AF_INET, target, &address.sin_addr)
            payload.withUnsafeBytes { bytes in
                _ = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(socketFD, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }

    private func receive() {
        var buffer = [UInt8](repeating: 0, count: 8192)
        var from = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &from) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(socketFD, &buffer, buffer.count, 0, $0, &length) }
        }
        guard count > 0 else { return }
        var hostBuffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &from.sin_addr, &hostBuffer, socklen_t(INET_ADDRSTRLEN))
        let host = String(cString: hostBuffer)
        guard let beacon = Beacon.parse(Data(buffer[0..<count]), host: host), beacon.id != identity.id else { return }
        onBeacon(beacon)
    }

    /// Adresy rozgłoszeniowe podsieci aktywnych interfejsów IPv4 (np. 192.168.1.255).
    static func broadcastAddresses() -> [String] {
        var result: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = pointer?.pointee {
            defer { pointer = entry.ifa_next }
            let flags = Int32(entry.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, flags & IFF_BROADCAST != 0,
                  let address = entry.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  let broadcast = entry.ifa_dstaddr else { continue }
            var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            broadcast.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                var addr = pointer.pointee.sin_addr
                inet_ntop(AF_INET, &addr, &host, socklen_t(INET_ADDRSTRLEN))
            }
            let text = String(cString: host)
            if !text.isEmpty, text != "0.0.0.0" { result.append(text) }
        }
        return result
    }

    /// Lokalne adresy IPv4 (do pokazania w ustawieniach, np. przy dodawaniu ręcznym na drugim komputerze).
    static func localAddresses() -> [String] {
        var result: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = pointer?.pointee {
            defer { pointer = entry.ifa_next }
            let flags = Int32(entry.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let address = entry.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                var addr = pointer.pointee.sin_addr
                inet_ntop(AF_INET, &addr, &host, socklen_t(INET_ADDRSTRLEN))
            }
            let text = String(cString: host)
            if !text.hasPrefix("169.254.") { result.append(text) }
        }
        return Array(Set(result)).sorted()
    }
}
