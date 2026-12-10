import CryptoKit
import XCTest
@testable import Ferry

/// Wspólne wektory z `testvectors/v1.json` — te same sprawdza wersja dla Windows.
final class ProtocolTests: XCTestCase {
    private var vectors: [String: Any]!

    override func setUpWithError() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "testvectors/v1.json")
        vectors = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func hex(_ key: String, in dict: [String: Any]? = nil) -> Data {
        Data(hexString: (dict ?? vectors)[key] as! String)
    }

    func testKeyDerivationMatchesVectors() throws {
        let client = try P256.KeyAgreement.PrivateKey(rawRepresentation: hex("clientPrivate"))
        let server = try P256.KeyAgreement.PrivateKey(rawRepresentation: hex("serverPrivate"))
        XCTAssertEqual(client.publicKey.x963Representation, hex("clientPublic"))
        let ecdh = try FerryCrypto.sharedSecret(client, peerPublicKey: hex("serverPublic"))
        XCTAssertEqual(ecdh, hex("ecdh"))
        XCTAssertEqual(try FerryCrypto.sharedSecret(server, peerPublicKey: hex("clientPublic")), ecdh)

        let pair = vectors["pair"] as! [String: Any]
        let pairKeys = FerryCrypto.deriveKeys(mode: .pair, ecdh: ecdh, clientNonce: hex("clientNonce"), serverNonce: hex("serverNonce"), pairedKey: nil)
        XCTAssertEqual(pairKeys.code, pair["code"] as? String)
        XCTAssertEqual(pairKeys.pairKey, hex("key", in: pair))
        XCTAssertEqual(pairKeys.clientToServer.withUnsafeBytes { Data($0) }, hex("c2s", in: pair))
        XCTAssertEqual(pairKeys.serverToClient.withUnsafeBytes { Data($0) }, hex("s2c", in: pair))

        let paired = vectors["paired"] as! [String: Any]
        let keys = FerryCrypto.deriveKeys(mode: .paired, ecdh: ecdh, clientNonce: hex("clientNonce"), serverNonce: hex("serverNonce"),
                                         pairedKey: hex("key", in: paired))
        XCTAssertNil(keys.code)
        XCTAssertEqual(keys.clientToServer.withUnsafeBytes { Data($0) }, hex("c2s", in: paired))
        XCTAssertEqual(keys.serverToClient.withUnsafeBytes { Data($0) }, hex("s2c", in: paired))
    }

    func testFramesMatchVectors() throws {
        let paired = vectors["paired"] as! [String: Any]
        for frame in vectors["frames"] as! [[String: Any]] {
            let key = SymmetricKey(data: hex(frame["direction"] as! String, in: paired))
            let counter = UInt64(frame["counter"] as! Int)
            XCTAssertEqual(try FerryCrypto.seal(hex("plaintext", in: frame), key: key, counter: counter), hex("sealed", in: frame))
            XCTAssertEqual(try FerryCrypto.open(hex("sealed", in: frame), key: key, counter: counter), hex("plaintext", in: frame))
            XCTAssertThrowsError(try FerryCrypto.open(hex("sealed", in: frame), key: key, counter: counter + 1), "Inny licznik = błąd")
        }
    }

    func testFileNamesMatchVectors() {
        for case let entry as [String: String] in vectors["fileNames"] as! [Any] {
            XCTAssertEqual(FileNames.sanitize(entry["in"]!), entry["out"], "wejście: \(entry["in"]!)")
        }
    }

    func testUniqueNames() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ferry-names-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(FileNames.unique("a.txt", in: dir), "a.txt")
        FileManager.default.createFile(atPath: dir.appending(path: "a.txt").path, contents: Data())
        FileManager.default.createFile(atPath: dir.appending(path: "a (1).txt").path, contents: Data())
        XCTAssertEqual(FileNames.unique("a.txt", in: dir), "a (2).txt")
        XCTAssertEqual(FileNames.split(".bashrc").1, "")
        XCTAssertEqual(FerryCrypto.formatCode("012345"), "012 345")
    }

    func testBeaconParsing() {
        let identity = LocalIdentity(id: "abc", name: "Mac", platform: "mac")
        let beacon = Beacon.parse(Beacon.payload(identity: identity, port: 47800), host: "10.0.0.2")
        XCTAssertEqual(beacon?.id, "abc")
        XCTAssertEqual(beacon?.port, 47800)
        XCTAssertNil(Beacon.parse(Data(#"{"ferry":2,"id":"x","port":1}"#.utf8), host: "x"))
        XCTAssertNil(Beacon.parse(Data("śmieci".utf8), host: "x"))
    }
}

extension Data {
    init(hexString: String) {
        var data = Data()
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            data.append(UInt8(hexString[index..<next], radix: 16)!)
            index = next
        }
        self = data
    }
}
