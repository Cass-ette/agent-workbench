import AppKit
import CoreImage
import XCTest
@testable import AgentWorkbench

final class SSHHostTests: XCTestCase {
    func testSSHQRMatchesCopyablePayloadWithoutPrivateFields() throws {
        let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI" + String(repeating: "A", count: 43)
        for jump in [false, true] {
            let route = jump ? "8ee70182-b726-4a45-864c-b7797bacb421" : nil
            let code = SSHConnectionCode(name: "实验室电脑", host: jump ? "127.0.0.1" : "192.168.1.2",
                                         user: "tester", port: 22, host_key: key, route: route)
            let payload = try code.payload()
            let prefix = jump ? "workbench-jump-v1:" : "workbench-ssh-v1:"
            XCTAssertTrue(payload.hasPrefix(prefix))
            let bytes = try XCTUnwrap(Data(base64Encoded: String(payload.dropFirst(prefix.count))))
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(Set(fields.keys), Set(["name", "host", "user", "port", "host_key", "platform", "remember"] + (jump ? ["route"] : [])))
            XCTAssertEqual(fields["route"] as? String, route)
            XCTAssertEqual(fields["name"] as? String, code.name)
            let image = try XCTUnwrap(SSHConnectionCode.qrImage(payload))
            XCTAssertEqual(image.width, image.height)
            XCTAssertEqual(Int(SSHConnectionCode.displayWidth(image)) * 2, image.width)
            let reader = try XCTUnwrap(CIDetector(ofType: CIDetectorTypeQRCode, context: nil))
            let feature = reader.features(in: CIImage(cgImage: image)).first as? CIQRCodeFeature
            XCTAssertEqual(feature?.messageString, payload)
            if let dir = ProcessInfo.processInfo.environment["AWB_QR_FIXTURES"] {
                let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(jump ? "mac-jump.png" : "mac-lan.png"))
            }
        }
    }

    func testBridgeUsesPrivateSocketAndIndependentSSH() throws {
        let id = UUID()
        let args = try XCTUnwrap(SSHHost.bridgeArguments("lab", route: id))
        XCTAssertTrue(args.contains("/tmp/awb-\(id.uuidString.lowercased()).sock:127.0.0.1:22"))
        XCTAssertTrue(args.contains("StrictHostKeyChecking=yes"))
        XCTAssertTrue(args.contains("ExitOnForwardFailure=yes"))
        XCTAssertTrue(args.contains("BatchMode=yes"))
        XCTAssertEqual(args.dropLast().last, "lab")
        for invalid in ["-o", "s lab", "s;echo", "lab\n", "user@host", ""] {
            XCTAssertNil(SSHHost.bridgeArguments(invalid, route: id))
        }
    }

    func testRemoteProjectUsesOnlyRemoteCLIAndQuotedDirectory() throws {
        let spec = try XCTUnwrap(SSHHost.launch("s", project: "~/a'b c", client: .claude))
        XCTAssertEqual(spec.executable, "/usr/bin/ssh")
        XCTAssertEqual(spec.arguments.last, "cd './a'\\''b c' && exec claude")
        XCTAssertFalse(spec.arguments.contains("-p"))
        XCTAssertFalse(spec.environment.contains { $0.contains("API_KEY=") })
        XCTAssertNil(SSHHost.launch("s", project: "/tmp\npwd", client: .codex))
        XCTAssertNil(SSHHost.launch("s", project: "-P", client: .codex))
    }

    @MainActor func testSSHBookmarkRequiresExplicitRelaunchAndNeverMatchesLocalHistory() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("tabs.json")
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = ManagerModel(modelDefaults: defaults)
        first.restoreTabLayout(at: file)
        first.sshAlias = "lab"
        first.sshProject = "~/demo"
        first.launchSSH()
        let tab = try XCTUnwrap(first.tabLayout.tabs.first)
        XCTAssertEqual(tab.projectKey, "lab:~/demo")
        let second = ManagerModel(modelDefaults: defaults)
        second.restoreTabLayout(at: file)
        second.selectTab(tab.id)
        XCTAssertTrue(second.sshSetupPresented)
        XCTAssertTrue(second.terminalSessions.isEmpty)
        XCTAssertEqual(second.sshAlias, "lab")
        second.launchSSH()
        XCTAssertEqual(second.tabLayout.tabs.count, 1)
        XCTAssertNotEqual(second.selectedTerminalID, tab.id)
        XCTAssertNil(TranscriptRequest(try XCTUnwrap(second.selectedTerminal)))
    }
}
