import XCTest
@testable import Ferry

/// Aktualizacja na Macu: z listy wydań bierzemy najnowsze z paczką dla Maca (wydania tylko z exe dla Windows pomijane).
final class UpdateListTests: XCTestCase {
    private func release(_ tag: String, _ assets: [String], draft: Bool = false) -> [String: Any] {
        ["tag_name": tag, "html_url": "https://github.com/gaddlyfr/Ferry/releases/tag/\(tag)", "draft": draft,
         "assets": assets.map { ["name": $0, "browser_download_url": "https://github.com/gaddlyfr/Ferry/releases/download/\(tag)/\($0)"] }]
    }

    func testPicksNewestReleaseWithZip() throws {
        let list = [release("v1.3.1", ["Ferry-1.3.1-Windows.exe"]), release("v1.3.0", ["Ferry-1.3.0.zip"], draft: true),
                    release("v1.2.0", ["Ferry-1.2.0.zip", "Ferry-1.2.0-Windows.exe"])]
        let picked = try GitHubReleaseFetcher.parseList(JSONSerialization.data(withJSONObject: list))
        XCTAssertEqual(picked.version, "v1.2.0")
        XCTAssertEqual(picked.downloadURL?.lastPathComponent, "Ferry-1.2.0.zip")
    }

    func testWithoutZipFallsBackToNewest() throws {
        let picked = try GitHubReleaseFetcher.parseList(JSONSerialization.data(withJSONObject: [release("v1.3.1", ["Ferry-1.3.1-Windows.exe"])]))
        XCTAssertEqual(picked.version, "v1.3.1")
        XCTAssertNil(picked.downloadURL)
        XCTAssertThrowsError(try GitHubReleaseFetcher.parseList(Data("{}".utf8)))
    }
}
