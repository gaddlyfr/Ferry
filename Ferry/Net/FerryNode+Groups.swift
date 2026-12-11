import CryptoKit
import Foundation

/// Grupy połączeń (PROTOCOL 9): dołączenie PIN-em = sparowanie bez porównywania kodów.
extension FerryNode {
    /// Wynik dołączenia: sparowany komputer i nazwa grupy u niego.
    struct GroupJoin: Sendable {
        var peer: PairedPeer
        var groupName: String
    }

    /// Dołącza do grupy przez komputer pod adresem (PIN znany: wpisany albo zapisany w grupie).
    func joinGroup(_ groupID: String, pin: String, host: String, port: UInt16) async throws -> GroupJoin {
        let channel = try await FrameChannel.connect(host: host, port: port)
        defer { channel.close() }
        channel.setTimeout(15)
        let session = try await Handshake.clientGroup(channel, identity: identity, group: groupID)
        return try await runGroupJoin(session, groupID: groupID, pin: pin, host: host, port: port)
    }

    /// Obie strony: wymiana `group-y`, potwierdzenia `group-ok`, zapis klucza. `pin` = nil → serwer (PIN z jego grupy).
    func runGroupJoin(_ session: Session, groupID: String, pin: String?, host: String?, port: UInt16?) async throws -> GroupJoin {
        let client = pin != nil
        let channel = session.channel
        channel.channel.setTimeout(15)
        let stored = groups?.group(groupID)
        guard let pin = pin ?? stored?.pin else { throw FerryError.remote(code: "no-group", message: nil) }
        guard let generator = GroupCrypto.generator(pin: pin, group: groupID, sid: session.sid) else {
            throw FerryError.protocolViolation("PIN")
        }
        let secret = P256.KeyAgreement.PrivateKey()
        let mine = try GroupCrypto.share(secret: secret, generator: generator)

        let theirs: Data
        if client {
            try await channel.send(["t": "group-y", "y": mine.base64EncodedString()])
            theirs = try await Self.receiveY(channel)
        } else {
            theirs = try await Self.receiveY(channel)
            try await channel.send(["t": "group-y", "y": mine.base64EncodedString()])
        }
        let shared = try GroupCrypto.shared(secret: secret, theirs: theirs)
        let isk = GroupCrypto.sessionKey(shared: shared, sid: session.sid, clientKey: session.clientKey, serverKey: session.serverKey,
                                         clientY: client ? mine : theirs, serverY: client ? theirs : mine)

        let groupName: String
        if client {
            try await channel.send(["t": "group-ok", "mac": GroupCrypto.confirmation(isk, client: true).base64EncodedString()])
            let reply: [String: Any]
            do {
                reply = try await channel.expect("group-ok")
            } catch FerryError.remote(code: "pin", let message) {
                await groupFailure(groupID)
                throw FerryError.remote(code: "pin", message: message)
            } catch let error as FerryError where error == .connectionClosed {
                // Druga strona zamknęła po naszym potwierdzeniu — tak robiłby ktoś, kto tylko zgaduje PIN.
                await groupFailure(groupID)
                throw error
            }
            guard let mac = (reply["mac"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  GroupCrypto.confirms(mac, isk: isk, client: false) else {
                await groupFailure(groupID)
                throw FerryError.remote(code: "pin", message: nil)
            }
            groupName = FerryGroup.cleanName(reply["name"] as? String ?? "")
        } else {
            let message = try await channel.receive()
            guard case let .message(json) = message, json["t"] as? String == "group-ok",
                  let mac = (json["mac"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  GroupCrypto.confirms(mac, isk: isk, client: true) else {
                try? await channel.send(["t": "error", "code": "pin"])
                await groupFailure(groupID)
                throw FerryError.remote(code: "pin", message: nil)
            }
            groupName = stored?.name ?? ""
            try await channel.send(["t": "group-ok", "mac": GroupCrypto.confirmation(isk, client: false).base64EncodedString(),
                                    "name": groupName])
        }

        // Udane: zapis jak po parowaniu (nowy klucz po obu stronach), z grupą.
        let key = GroupCrypto.pairKey(isk, sid: session.sid)
        let existing = store.peer(session.peer.id)
        var peer = existing ?? PairedPeer(id: session.peer.id, name: session.peer.name, platform: session.peer.platform, key: key)
        peer.key = key
        peer.name = session.peer.name
        if let host { peer.lastHost = host }
        if let port { peer.lastPort = port }
        if existing == nil { peer.viaGroup = true }
        if !peer.groupIDs.contains(groupID) { peer.groups = (peer.groupIDs + [groupID]).sorted() }
        store.save(peer)
        if let host { addresses.note(peer.id, host: host, port: port ?? peer.lastPort ?? Self.defaultPort, source: client ? .success : .incoming) }
        Self.log.info("grupa: dołączenie udane (\(client ? "wychodzące" : "przychodzące", privacy: .public))")
        let saved = peer
        await MainActor.run {
            delegate?.node(self, didPair: saved)
            delegate?.node(self, joinedGroup: groupID, peer: saved, incoming: !client)
        }
        if client { try? await channel.send(["t": "bye"]) }
        return GroupJoin(peer: saved, groupName: groupName)
    }

    private static func receiveY(_ channel: SecureChannel) async throws -> Data {
        let json = try await channel.expect("group-y")
        guard let y = (json["y"] as? String).flatMap({ Data(base64Encoded: $0) }), y.count == 32 else {
            throw FerryError.protocolViolation("zły group-y")
        }
        return y
    }

    private func groupFailure(_ groupID: String) async {
        let locked = groups?.noteFailure(groupID) ?? false
        Self.log.notice("grupa: błędny PIN\(locked ? " — grupa zablokowana" : "", privacy: .public)")
        await MainActor.run { delegate?.node(self, groupPINFailed: groupID, locked: locked) }
    }

    /// Daje znać członkowi grupy, że z niej wychodzimy (`group-leave`, PROTOCOL 9).
    func notifyGroupLeave(_ groupID: String, to peer: PairedPeer, host: String, port: UInt16) async throws {
        let session = try await openSession(to: peer, host: host, port: port)
        defer { session.channel.close() }
        guard session.has(Caps.group) else { return }
        session.channel.channel.setTimeout(10)
        try await session.channel.send(["t": "group-leave", "group": groupID])
        _ = try await session.channel.expect("ok")
        try? await session.channel.send(["t": "bye"])
    }

    /// Strona odbierająca `group-leave`. Zwraca true, jeśli to była ta wiadomość.
    func serveGroupLeave(_ type: String, json: [String: Any], session: Session, peer: PairedPeer) async throws -> Bool {
        guard type == "group-leave" else { return false }
        guard let groupID = (json["group"] as? String)?.lowercased(), !groupID.isEmpty, groupID.count <= 64 else {
            throw FerryError.protocolViolation("group-leave")
        }
        try await session.channel.send(["t": "ok"])
        let peerID = peer.id
        await MainActor.run { delegate?.node(self, peer: peerID, leftGroup: groupID) }
        return true
    }

    /// Daje znać członkowi grupy, że nadajemy (albo przestaliśmy nadawać) ekran grupie (`group-stream`, PROTOCOL 9.8).
    func notifyGroupStream(_ groupID: String, on: Bool, to peer: PairedPeer, host: String, port: UInt16) async throws {
        let session = try await openSession(to: peer, host: host, port: port)
        defer { session.channel.close() }
        guard session.has(Caps.groupScreen) else { return }
        session.channel.channel.setTimeout(10)
        try await session.channel.send(["t": "group-stream", "group": groupID, "on": on])
        _ = try await session.channel.expect("ok")
        try? await session.channel.send(["t": "bye"])
    }

    func serveGroupStream(_ type: String, json: [String: Any], session: Session, peer: PairedPeer) async throws -> Bool {
        guard type == "group-stream" else { return false }
        guard let groupID = (json["group"] as? String)?.lowercased(), !groupID.isEmpty, groupID.count <= 64 else {
            throw FerryError.protocolViolation("group-stream")
        }
        let on = json["on"] as? Bool ?? false
        try await session.channel.send(["t": "ok"])
        let peerID = peer.id
        await MainActor.run { delegate?.node(self, peer: peerID, groupStream: groupID, on: on) }
        return true
    }
}

