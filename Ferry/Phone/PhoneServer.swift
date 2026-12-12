import Foundation
import Network

/// Plik udostępniony telefonowi do pobrania.
struct SharedFile: Identifiable, Equatable, Sendable {
    let id: String
    let url: URL
    let name: String
    let size: Int64
}

/// Telefon bez aplikacji: mały serwer HTTP w sieci lokalnej (jak `PhoneServer.cs`). Adres zawiera losowy token (kod QR),
/// bez niego — 404. Telefon wysyła pliki (PUT, surowe bajty) i pobiera udostępnione. Tylko adresy prywatne (LAN, Tailscale).
final class PhoneServer: @unchecked Sendable {
    static let defaultPort: UInt16 = 47802
    static let maxUpload: Int64 = 8 * 1024 * 1024 * 1024 // 8 GB na plik

    let token = PhoneServer.base64URL(FerryCrypto.randomBytes(12))
    private(set) var port: UInt16 = 0
    private let downloads: URL
    private let page: Data
    private let queue = DispatchQueue(label: "ferry.phone")
    private let lock = NSLock()
    private var listener: NWListener?
    private var shared: [SharedFile] = []

    /// Telefon przysłał plik (zapisany plik, rozmiar). Wywoływane poza wątkiem głównym.
    var onReceived: (@Sendable (URL, Int64) -> Void)?
    /// Telefon pobrał udostępniony plik.
    var onDownloaded: (@Sendable (SharedFile) -> Void)?

    init(downloads: URL, deviceName: String) {
        self.downloads = downloads
        let html = Bundle.main.url(forResource: "phone", withExtension: "html").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        page = Data(html.replacingOccurrences(of: "{{NAME}}", with: Self.htmlEscape(deviceName)).utf8)
    }

    /// Nasłuchuje na pierwszym wolnym porcie z 47802–47811 (0 = dowolny, do testów).
    func start(preferredPort: UInt16 = PhoneServer.defaultPort) throws {
        let candidates: [UInt16] = preferredPort == 0 ? [0] : Array(preferredPort..<(preferredPort + 10))
        for candidate in candidates {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            guard let listener = try? NWListener(using: parameters, on: candidate == 0 ? .any : NWEndpoint.Port(rawValue: candidate)!) else { continue }
            let semaphore = DispatchSemaphore(value: 0)
            var ready = false
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: ready = true; semaphore.signal()
                case .failed, .cancelled: semaphore.signal()
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                Task { await self.handle(connection) }
            }
            listener.start(queue: queue)
            _ = semaphore.wait(timeout: .now() + 3)
            listener.stateUpdateHandler = nil
            guard ready, let port = listener.port?.rawValue else { listener.cancel(); continue }
            self.listener = listener
            self.port = port
            return
        }
        throw FerryError.remote(code: "busy", message: String(localized: "Nie udało się otworzyć portu dla telefonu."))
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    func url(for host: String) -> String { "http://\(host):\(port)/\(token)/" }

    var sharedFiles: [SharedFile] { lock.withLock { shared } }

    func share(_ urls: [URL]) {
        lock.withLock {
            for url in urls where !shared.contains(where: { $0.url == url }) {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0
                shared.append(SharedFile(id: Self.base64URL(FerryCrypto.randomBytes(6)), url: url, name: url.lastPathComponent.precomposedStringWithCanonicalMapping, size: Int64(size)))
            }
        }
    }

    func unshare(_ id: String) {
        lock.withLock { shared.removeAll { $0.id == id } }
    }

    /// Adresy prywatne: 10/8, 172.16/12, 192.168/16, 100.64/10 (Tailscale), 169.254/16, pętla zwrotna; IPv6 lokalne.
    static func isPrivate(_ host: String) -> Bool {
        var text = host.components(separatedBy: "%").first ?? host
        if text.hasPrefix("::ffff:") { text = String(text.dropFirst(7)) }
        if text == "::1" { return true }
        if text.contains(":") {
            let lower = text.lowercased()
            return lower.hasPrefix("fe8") || lower.hasPrefix("fe9") || lower.hasPrefix("fea") || lower.hasPrefix("feb")
                || lower.hasPrefix("fc") || lower.hasPrefix("fd")
        }
        let b = text.split(separator: ".").compactMap { UInt8($0) }
        guard b.count == 4 else { return false }
        return b[0] == 127 || b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
            || (b[0] == 100 && (64...127).contains(b[1])) || (b[0] == 169 && b[1] == 254)
    }

    // MARK: Połączenie

    private struct Request {
        var method: String
        var path: String
        var headers: [String: String]
        var leftover: Data
    }

    private func handle(_ connection: NWConnection) async {
        let io = Connection(connection, queue: queue)
        defer { io.close() }
        do {
            try await io.start()
            guard let host = io.remoteHost, Self.isPrivate(host) else { return }
            io.setTimeout(15)
            guard let request = try await readRequest(io) else { return }
            try await route(request, io)
        } catch {
            // Zerwane połączenie z telefonem — bez komunikatu.
        }
    }

    /// Wiersz żądania i nagłówki (do 16 KB); reszta odczytanych bajtów to początek treści.
    private func readRequest(_ io: Connection) async throws -> Request? {
        var buffer = Data()
        let separator = Data("\r\n\r\n".utf8)
        var headerEnd: Range<Data.Index>?
        while true {
            headerEnd = buffer.range(of: separator)
            if headerEnd != nil { break }
            guard buffer.count < 16 * 1024, let chunk = try await io.receive(max: 16 * 1024 - buffer.count) else { return nil }
            buffer.append(chunk)
        }
        guard let end = headerEnd, let text = String(data: buffer[..<end.lowerBound], encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return Request(method: first[0].uppercased(), path: String(first[1]), headers: headers, leftover: Data(buffer[end.upperBound...]))
    }

    private func route(_ request: Request, _ io: Connection) async throws {
        let path = request.path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let prefix = "/\(token)/"
        guard path.hasPrefix(prefix) else {
            return try await respond(io, 404, "text/plain; charset=utf-8", Data("Nie znaleziono".utf8))
        }
        let rest = String(path.dropFirst(prefix.count))
        switch (request.method, rest) {
        case ("GET", ""):
            try await respond(io, 200, "text/html; charset=utf-8", page)
        case ("GET", "list"):
            let list = sharedFiles.map { ["id": $0.id, "name": $0.name, "size": $0.size] as [String: Any] }
            try await respond(io, 200, "application/json", try JSONSerialization.data(withJSONObject: list))
        case ("GET", _) where rest.hasPrefix("file/"):
            try await sendFile(io, id: String(rest.dropFirst(5)))
        case ("PUT", "upload"):
            try await receiveFile(request, io)
        default:
            try await respond(io, 404, "text/plain; charset=utf-8", Data("Nie znaleziono".utf8))
        }
    }

    private func sendFile(_ io: Connection, id: String) async throws {
        guard let file = sharedFiles.first(where: { $0.id == id }), let handle = try? FileHandle(forReadingFrom: file.url) else {
            return try await respond(io, 404, "text/plain; charset=utf-8", Data("Nie ma już tego pliku".utf8))
        }
        defer { try? handle.close() }
        let length = (try? handle.seekToEnd()) ?? 0
        try handle.seek(toOffset: 0)
        // Tylko drukowalne ASCII w nagłówku (znak nowej linii w nazwie pliku rozbiłby odpowiedź HTTP).
        let ascii = String(file.name.unicodeScalars.map { $0.isASCII && $0.value >= 0x20 && $0.value != 0x7F && $0 != "\"" && $0 != "\\" ? Character($0) : "_" })
        let encoded = file.name.addingPercentEncoding(withAllowedCharacters: .urlUnreservedAllowed) ?? ascii
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(length)\r\n"
            + "Content-Disposition: attachment; filename=\"\(ascii)\"; filename*=UTF-8''\(encoded)\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        try await io.send(Data(head.utf8))
        while true {
            io.setTimeout(30)
            guard let data = try handle.read(upToCount: 1 << 16), !data.isEmpty else { break }
            try await io.send(data)
        }
        onDownloaded?(file)
    }

    /// PUT /token/upload z nagłówkiem X-File-Name (zakodowany jak w URL) i Content-Length; treść = bajty pliku.
    private func receiveFile(_ request: Request, _ io: Connection) async throws {
        guard let length = request.headers["content-length"].flatMap(Int64.init), length >= 0, length <= Self.maxUpload else {
            return try await respond(io, 411, "text/plain; charset=utf-8", Data("Brak rozmiaru albo za duży plik".utf8))
        }
        let raw = request.headers["x-file-name"].flatMap { $0.removingPercentEncoding } ?? "plik"
        // Tylko sama nazwa (bez folderów i „..”), oczyszczona jak przy zwykłym odbiorze.
        let last = raw.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last {
            !$0.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).isEmpty
        }.map(String.init) ?? "plik"
        let name = FileNames.components(FileNames.sanitize(last)).last ?? "plik"
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let part = downloads.appending(path: ".ferry-phone-\(UUID().uuidString.lowercased()).part")
        FileManager.default.createFile(atPath: part.path, contents: nil)
        do {
            let output = try FileHandle(forWritingTo: part)
            var received: Int64 = 0
            do {
                defer { try? output.close() }
                let first = request.leftover.prefix(Int(min(Int64(request.leftover.count), length)))
                try output.write(contentsOf: first)
                received = Int64(first.count)
                while received < length {
                    io.setTimeout(30)
                    guard let chunk = try await io.receive(max: Int(min(Int64(1 << 16), length - received))) else {
                        throw FerryError.connectionClosed
                    }
                    try output.write(contentsOf: chunk)
                    received += Int64(chunk.count)
                }
            }
            let final: URL = try lock.withLock { // ta sama nazwa z dwóch wysyłek naraz
                let target = downloads.appending(path: FileNames.unique(name, in: downloads))
                try FileManager.default.moveItem(at: part, to: target)
                return target
            }
            try await respond(io, 200, "application/json", try JSONSerialization.data(withJSONObject: ["name": final.lastPathComponent]))
            onReceived?(final, length)
        } catch {
            try? FileManager.default.removeItem(at: part)
            throw error
        }
    }

    private func respond(_ io: Connection, _ status: Int, _ type: String, _ body: Data) async throws {
        let reason = switch status {
        case 200: "OK"
        case 404: "Not Found"
        case 411: "Length Required"
        default: "Error"
        }
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
        try await io.send(Data(head.utf8) + body)
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    }

    static func htmlEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&#39;")
    }
}

/// Połączenie TCP z prostymi odczytami/zapisami async i limitem bezczynności.
private final class Connection: @unchecked Sendable {
    let connection: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var deadline: DispatchWorkItem?

    init(_ connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    var remoteHost: String? {
        if case let .hostPort(host, _) = connection.endpoint { return FrameChannel.describe(host) }
        return nil
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = Once(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(())
                case .failed, .cancelled: once.fail(FerryError.connectionClosed)
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    /// Po tylu sekundach bez postępu połączenie zostaje zamknięte.
    func setTimeout(_ seconds: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in self?.connection.cancel() }
        lock.withLock {
            deadline?.cancel()
            deadline = work
        }
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// nil = druga strona skończyła wysyłać.
    func receive(max: Int) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: Swift.max(1, max)) { data, _, complete, error in
                if let data, !data.isEmpty { continuation.resume(returning: data) } else if let error { continuation.resume(throwing: error) } else if complete {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func close() {
        lock.withLock { deadline?.cancel() }
        connection.send(content: nil, isComplete: true, completion: .idempotent)
        queue.asyncAfter(deadline: .now() + 1) { [connection] in connection.cancel() }
    }
}

private extension CharacterSet {
    static let urlUnreservedAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
}
