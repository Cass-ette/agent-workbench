import Foundation
import XCTest
@testable import AgentWorkbench

private final class URLRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URL] = []
    func append(_ url: URL) { lock.lock(); defer { lock.unlock() }; storage.append(url) }
    var values: [URL] { lock.lock(); defer { lock.unlock() }; return storage }
}

final class ReleaseFeedTests: XCTestCase {
    let address = "https://github.com/Cass-ette/claude-cchp-manager/releases/download/test/update.json"

    @MainActor
    func testClientDownloadEventsAreSeparateFromInventory() async throws {
        let pipe = Pipe()
        let records = """
        {"stage":"connecting","received":0,"attempt":1}
        {"stage":"downloading","received":2000000,"attempt":2}
        {"stage":"verifying","received":0,"attempt":1}
        [{"id":"codex","size":8000000,"source":"missing","target":"1.0.0","newer":false,"installable":true}]

        """
        try pipe.fileHandleForWriting.write(contentsOf: Data(records.utf8))
        try pipe.fileHandleForWriting.close()
        var steps = [ClientInstallProgress]()
        let data = await ClientInstallProgress.read(pipe.fileHandleForReading) { steps.append($0) }
        let items = try JSONDecoder().decode([DesktopClient].self, from: data)
        XCTAssertEqual(steps.map(\.stage), [.connecting, .downloading, .verifying])
        XCTAssertEqual(steps[1].label(total: items[0].size), "重试 1/2 · 下载中 25% · 2.0 / 8.0 MB")
    }

    func release(preview: Bool, published: String, draft: Bool = false, address: String? = nil) -> WorkbenchRelease {
        WorkbenchRelease(draft: draft, prerelease: preview, published_at: published,
                         assets: [.init(name: "update.json", browser_download_url: URL(string: address ?? self.address)!)])
    }

    func testSelectsNewestPublishedManifestIncludingPreviews() {
        let stable = release(preview: false, published: "2026-01-01")
        let preview = release(preview: true, published: "2026-02-01")
        XCTAssertEqual(ReleaseFeed.select([stable, preview])?.url.absoluteString, address)
        XCTAssertEqual(ReleaseFeed.select([preview, stable])?.url.absoluteString, address)
        XCTAssertEqual(ReleaseFeed.select([stable, release(preview: true, published: "2026-03-01", draft: true)])?.url.absoluteString, address)
    }

    func testVersionControlsPreviewStatus() {
        let versions = ["0.1.16", "1.1.0", "1.2.0-alpha.1", "1.2.0-beta.2", "1.2.0-beta.10", "1.2.0-rc.1", "1.2.0"]
        let keys = versions.compactMap(ReleaseFeed.versionOrder)
        XCTAssertEqual(keys.count, versions.count)
        for (old, new) in zip(keys, keys.dropFirst()) { XCTAssertTrue(old.lexicographicallyPrecedes(new)) }
        XCTAssertNil(ReleaseFeed.versionOrder("1.2.0-beta.01"))
    }

    func testFixedManifestDoesNotNeedTheAPI() async throws {
        let reads = URLRecorder()
        let value = try await ReleaseFeed.load(read: { url in
            reads.append(url)
            if url != ReleaseFeed.manifestURL { throw NSError(domain: "HTTP 403", code: 403) }
            return Data("16".utf8)
        }, decode: { try JSONDecoder().decode(Int.self, from: $0) })
        XCTAssertEqual(value, 16)
        XCTAssertEqual(reads.values, [ReleaseFeed.manifestURL])
    }

    func testInvalidPrimaryFallsBackWithoutUsingTheReleaseLabel() async throws {
        let reads = URLRecorder()
        let manifestAddress = address
        let releaseJSON = Data(("[{\"draft\":false,\"prerelease\":false,\"published_at\":\"2026-01-01\",\"assets\":[{\"name\":\"update.json\",\"browser_download_url\":\"" + manifestAddress + "\"}]}]").utf8)
        let value = try await ReleaseFeed.load(read: { url in
            reads.append(url)
            if url == ReleaseFeed.manifestURL { return Data("broken JSON".utf8) }
            return url == ReleaseFeed.url ? releaseJSON : Data("16".utf8)
        }, decode: { try JSONDecoder().decode(Int.self, from: $0) })
        XCTAssertEqual(value, 16)
        XCTAssertEqual(reads.values, [ReleaseFeed.manifestURL, ReleaseFeed.url, URL(string: manifestAddress)!])
    }

    func testBothFailuresAreVisible() async {
        let manifestURL = ReleaseFeed.manifestURL
        do {
            let _: Int = try await ReleaseFeed.load(read: { url in
                throw NSError(domain: "update", code: 1, userInfo: [NSLocalizedDescriptionKey:
                    url == manifestURL ? "HTTP 404" : "HTTP 403"])
            }, decode: { try JSONDecoder().decode(Int.self, from: $0) })
            XCTFail("Must report failure instead of claiming the app is up to date")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("HTTP 404"))
            XCTAssertTrue(error.localizedDescription.contains("HTTP 403"))
        }
    }

    func testAcceptsPackagesPublishedAfterTheRepositoryRename() {
        let renamed = address.replacingOccurrences(of: "claude-cchp-manager", with: "agent-workbench")
        XCTAssertEqual(ReleaseFeed.select([release(preview: true, published: "2026-01-01", address: renamed)])?.url.absoluteString, renamed)
    }

    func testRejectsUntrustedOrMissingManifest() {
        for bad in [address.replacingOccurrences(of: "github.com", with: "example.com"), address + "?extra=1",
                    address.replacingOccurrences(of: "Cass-ette/", with: "other/"), address + ".zip"] {
            XCTAssertNil(ReleaseFeed.select([release(preview: true, published: "2026-01-01", address: bad)]))
        }
        XCTAssertNil(ReleaseFeed.select([WorkbenchRelease(draft: false, prerelease: false, published_at: "2026-01-01", assets: [])]))
    }
}
