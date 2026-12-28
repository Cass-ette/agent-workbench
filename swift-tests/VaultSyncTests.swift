import Foundation
import XCTest
@testable import AgentWorkbench

final class VaultSyncTests: XCTestCase {
    func testMatchesSharedCrossPlatformE2EETestVector() throws {
        let salt = Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
                         0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff])
        let nonce = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
                          0x09, 0x0a, 0x0b, 0x0c])
        let plaintext = Data(#"{"schema":1,"profiles":[{"id":"p-demo","name":"Demo","gateway":"https://api.example.com/v1","api_key":"sk-secret-123"}],"routes":[]}"#.utf8)

        let env = try VaultCrypto.encryptBytes(
            plaintext,
            passphrase: "workbench-test-pass",
            salt: salt,
            nonce: nonce,
            iterations: 1000,
            updatedAt: 1798447200,
            deviceName: "TestMac"
        )

        XCTAssertEqual(env.salt, "ABEiM0RVZneImaq7zN3u/w==")
        XCTAssertEqual(env.nonce, "AQIDBAUGBwgJCgsM")
        XCTAssertEqual(
            env.ciphertext,
            "x3O+mxMobzCzLXgvZgFJe5ZhF5I+/IdwT7sVtzTVXPpdPQ3M/rwFSwyGlNARYJmNeCswSZIUisHDC81EQQ4uTmPZvDwKa2iSOxiKqM+cgpyJxLZj8wqSp2IFrNoOgGvNJtgqbFJZv5pTh1ZEs3bYqZ1E0AfVDuUxw176jE17NAU5wHRWHHKRLXwY/dLGSLlTkam6AA=="
        )

        let decrypted = try VaultCrypto.decryptBytes(env, passphrase: "workbench-test-pass")
        XCTAssertEqual(decrypted, plaintext)

        XCTAssertThrowsError(try VaultCrypto.decryptBytes(env, passphrase: "wrong-pass"))

        var tampered = env
        var ctBytes = Data(base64Encoded: env.ciphertext)!
        ctBytes[0] ^= 0x01
        tampered.ciphertext = ctBytes.base64EncodedString()
        XCTAssertThrowsError(try VaultCrypto.decryptBytes(tampered, passphrase: "workbench-test-pass"))

        var wrongAad = env
        wrongAad.aad = "other-aad"
        XCTAssertThrowsError(try VaultCrypto.decryptBytes(wrongAad, passphrase: "workbench-test-pass"))
    }

    func testMergeRespectsTimestampsTombstonesAndDeduplicatesProfiles() {
        let local = VaultPayload(
            schema: 1,
            updated_at: 200,
            profiles: [
                SyncedProfile(id: "local-dup", name: "AutoBits", gateway: "https://api.autobits.cc", api_key: "sk-old", updated_at: 100),
                SyncedProfile(id: "p-deleted", name: "OldOne", gateway: "https://old.example.com", api_key: "sk-del", updated_at: 100),
                SyncedProfile(id: "p-local-only", name: "LocalOnly", gateway: "https://local.example.com", api_key: "sk-local", updated_at: 180),
            ],
            routes: [
                SyncedRoute(
                    id: "route-1",
                    name: "主路由",
                    protocolName: "anthropic",
                    rules: [RouteRule(id: "r1", label: "默认", match_pattern: "*", nodes: [RouteNode(id: "n1", profile_id: "local-dup")])],
                    updated_at: 150
                )
            ]
        )

        let remote = VaultPayload(
            schema: 1,
            updated_at: 210,
            profiles: [
                SyncedProfile(id: "p-mac-123", name: "AutoBits", gateway: "https://api.autobits.cc/", api_key: "sk-newer", updated_at: 205),
                SyncedProfile(id: "p-remote-new", name: "RemoteNew", gateway: "https://remote.example.com", api_key: "sk-remote", updated_at: 200),
            ],
            routes: [],
            deleted_profiles: ["p-deleted": 190]
        )

        let (merged, summary) = VaultMerger.merge(local: local, remote: remote, direction: .merge, now: 220)
        XCTAssertEqual(merged.profiles.map(\.id), ["p-mac-123", "p-local-only", "p-remote-new"])
        XCTAssertEqual(merged.profiles.first?.api_key, "sk-newer")
        XCTAssertEqual(merged.routes.first?.rules.first?.nodes.first?.profile_id, "p-mac-123")
        XCTAssertEqual(summary.totalProfiles, 3)
        XCTAssertEqual(summary.totalRoutes, 1)
    }

    func testPairingCodeAndSecretStorePermissions() throws {
        let bundle = VaultPairingBundle(
            v: 1,
            provider: "github_gist",
            github_token: "ghp_demo123",
            gist_id: "gist42",
            passphrase: "my-secret-pass"
        )
        let code = try VaultCrypto.encodePairingCode(bundle)
        XCTAssertTrue(code.hasPrefix(vaultPairingPrefix))
        XCTAssertEqual(try VaultCrypto.decodePairingCode(code), bundle)
        XCTAssertThrowsError(try VaultCrypto.decodePairingCode("https://evil.example.com"))

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vault-sync-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = VaultSyncStore(rootDir: tmp)
        try store.writeSecret("passphrase", value: "top-secret-pass")
        XCTAssertEqual(store.readSecret("passphrase"), "top-secret-pass")
        let secretPath = tmp.appendingPathComponent("keys/.sync-passphrase.secret").path
        let attrs = try FileManager.default.attributesOfItem(atPath: secretPath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)
        store.clearSecret("passphrase")
        XCTAssertNil(store.readSecret("passphrase"))
    }
}
