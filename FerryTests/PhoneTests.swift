import XCTest
@testable import Ferry

/// Te same przypadki co PhoneTests.cs.
final class PhoneTests: XCTestCase {
    private var root: URL!
    private var server: PhoneServer!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "ferry-phone-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        server = PhoneServer(downloads: root.appending(path: "dl"), deviceName: "Mac <test>")
        try server.start(preferredPort: 0)
    }

    override func tearDownWithError() throws {
        server.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private func url(_ rest: String = "") -> URL { URL(string: server.url(for: "127.0.0.1") + rest)! }

    private func get(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await URLSession.shared.data(from: url)
        return (data, response as! HTTPURLResponse)
    }

    func testPageNeedsTokenAndEscapesName() async throws {
        let (page, response) = try await get(url())
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertTrue(String(decoding: page, as: UTF8.self).contains("Mac &lt;test&gt;"))
        let (_, wrong) = try await get(URL(string: "http://127.0.0.1:\(server.port)/zly-token/")!)
        XCTAssertEqual(wrong.statusCode, 404)
        let (_, bare) = try await get(URL(string: "http://127.0.0.1:\(server.port)/")!)
        XCTAssertEqual(bare.statusCode, 404)
    }

    func testUploadSavesFileWithSafeUniqueName() async throws {
        let received = Counter()
        server.onReceived = { _, _ in received.increment() }
        let data = Data((0..<300_000).map { _ in UInt8.random(in: 0...255) })
        for _ in 0..<2 {
            var request = URLRequest(url: url("upload"))
            request.httpMethod = "PUT"
            request.setValue("../Zdjęcie: 1.jpg".addingPercentEncoding(withAllowedCharacters: .alphanumerics), forHTTPHeaderField: "X-File-Name")
            let (_, response) = try await URLSession.shared.upload(for: request, from: data)
            XCTAssertEqual((response as! HTTPURLResponse).statusCode, 200)
        }
        let dl = root.appending(path: "dl")
        let files = try FileManager.default.contentsOfDirectory(atPath: dl.path).sorted()
        XCTAssertEqual(files, ["Zdjęcie 1 (1).jpg", "Zdjęcie 1.jpg"])
        XCTAssertEqual(try Data(contentsOf: dl.appending(path: "Zdjęcie 1.jpg")), data)
        XCTAssertEqual(received.value, 2)
    }

    func testSharedFilesAreListedAndDownloadable() async throws {
        let file = root.appending(path: "raport ż.pdf")
        try Data("treść".utf8).write(to: file)
        server.share([file])
        let (listData, _) = try await get(url("list"))
        let list = try XCTUnwrap(JSONSerialization.jsonObject(with: listData) as? [[String: Any]])
        XCTAssertEqual(list.first?["name"] as? String, "raport ż.pdf")
        let id = try XCTUnwrap(list.first?["id"] as? String)
        let (body, response) = try await get(url("file/\(id)"))
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "treść")
        let disposition = response.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        XCTAssertTrue(disposition.contains("filename*=UTF-8''raport%20%C5%BC.pdf"), disposition)
        server.unshare(id)
        let (_, gone) = try await get(url("file/\(id)"))
        XCTAssertEqual(gone.statusCode, 404)
    }

    func testOnlyPrivateAddresses() {
        for (address, expected) in [("192.168.1.10", true), ("10.0.0.5", true), ("100.101.7.12", true), ("172.20.1.1", true),
                                    ("8.8.8.8", false), ("172.32.0.1", false), ("127.0.0.1", true), ("::ffff:192.168.0.2", true)] {
            XCTAssertEqual(PhoneServer.isPrivate(address), expected, address)
        }
    }
}
