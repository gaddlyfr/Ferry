import Foundation

/// Odpowiedź na `clip-get` (PROTOCOL 7.2).
enum ClipboardPull: Sendable {
    /// Pobieranie schowka wyłączone w ustawieniach.
    case disabled
    case empty
    case content(ClipboardContent)
}

extension FerryNode {
    /// Odsyła nasz schowek tak, jakby go wysyłał; zwraca true, jeśli to była ta wiadomość. Rozmowa trwa dalej.
    func serveClipGet(_ type: String, session: Session) async throws -> Bool {
        guard type == "clip-get" else { return false }
        let channel = session.channel
        let pull = await MainActor.run { delegate?.nodeClipboardForPull(self) } ?? .disabled
        switch pull {
        case .disabled:
            try await channel.send(["t": "error", "code": "disabled"])
        case .empty:
            try await channel.send(["t": "error", "code": "empty"])
        case let .content(content) where content.plainText != nil:
            guard let message = try? Self.clipMessage(content, session: session) else {
                try await channel.send(["t": "error", "code": "too-big"])
                return true
            }
            try await channel.send(message)
        case .content(.text), .content(.rich):
            try await channel.send(["t": "error", "code": "too-big"])
        case let .content(.image(png)):
            guard session.has(Caps.clipImage), Int64(png.count) <= Self.maxImageBytes else {
                try await channel.send(["t": "error", "code": "too-big"])
                return true
            }
            try await channel.send(["t": "clip-image", "format": "png", "size": png.count])
            var offset = 0
            while offset < png.count {
                let end = min(offset + Self.chunkSize, png.count)
                try await channel.send(chunk: png.subdata(in: offset..<end))
                offset = end
            }
            try await channel.send(["t": "clip-image-end", "sha256": FerryCrypto.sha256Hex(png)])
        }
        return true
    }

    /// Pobiera schowek drugiego komputera. Błędy: `empty`, `disabled`, `unsupported` (starsza wersja).
    func clipboard(of peer: PairedPeer, host: String, port: UInt16) async throws -> ClipboardContent {
        let session = try await openSession(to: peer, host: host, port: port)
        defer { session.channel.close() }
        let channel = session.channel
        guard session.has(Caps.clipGet) else { throw FerryError.remote(code: "unsupported", message: nil) }
        channel.channel.setTimeout(30)
        try await channel.send(["t": "clip-get"])
        guard case let .message(first) = try await channel.receive() else { throw FerryError.protocolViolation("clip-get") }
        let result: ClipboardContent
        switch first["t"] as? String {
        case "clip":
            guard let text = first["text"] as? String else { throw FerryError.protocolViolation("clip") }
            result = session.has(Caps.clipRich) ? RichText.content(text: text, json: first) : .text(text)
        case "clip-image":
            let size = (first["size"] as? NSNumber)?.int64Value ?? -1
            guard size >= 0, size <= Self.maxImageBytes else { throw FerryError.remote(code: "too-big", message: nil) }
            let image = ImageReceiver(expected: size)
            while true {
                switch try await channel.receive() {
                case let .chunk(data):
                    try image.append(data)
                    continue
                case let .message(json):
                    guard json["t"] as? String == "clip-image-end" else { throw FerryError.protocolViolation("clip-image-end") }
                    guard let png = image.finish(sha256: json["sha256"] as? String ?? "") else {
                        throw FerryError.remote(code: "checksum", message: nil)
                    }
                    result = .image(png)
                }
                break
            }
        case "error":
            throw FerryError.remote(code: first["code"] as? String ?? "?", message: nil)
        default:
            throw FerryError.protocolViolation("clip-get")
        }
        try? await channel.send(["t": "bye"])
        return result
    }
}
