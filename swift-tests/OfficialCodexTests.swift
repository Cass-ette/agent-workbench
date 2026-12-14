import XCTest
@testable import AgentWorkbench

final class OfficialCodexTests: XCTestCase {
    func testRecentOfficialSkipsGatewayGlobalAndArchivedRowsWithoutFallingBack() {
        func entry(_ id: String, _ profile: String, scope: String = "workbench", archived: Bool = false) -> LocalHistoryEntry {
            LocalHistoryEntry(sessionID: id, history_ref: id, client: "codex", title: id,
                workspace: "/project", model: "model", configured_model: nil, profile_id: profile,
                profile_name: "test", gateway: "", updated_at: 0, scope: scope, preview: nil, archived: archived)
        }
        let profile = OfficialCodex.profile.id
        let others = [entry("gateway", "custom"), entry("system", profile, scope: "global"),
                      entry("old", profile, archived: true)]
        XCTAssertNil(OfficialCodex.recent(in: others, officialOnly: true))
        let rows = others + [entry("latest", profile), entry("previous", profile)]
        XCTAssertEqual(OfficialCodex.recent(in: rows, officialOnly: true)?.sessionID, "latest")
        XCTAssertEqual(OfficialCodex.recent(in: rows, officialOnly: false)?.sessionID, "gateway")
    }

    func testAccountCommandsDoNotUseInteractiveTerminalOrRecordLoginOutput() {
        for action in [OfficialCodex.Action.login, .logout, .status] {
            let process = OfficialCodex.accountProcess(python: "/stub", script: "/backend.py", action: action)
            XCTAssertEqual(process.executableURL?.path, "/stub")
            XCTAssertEqual(process.arguments, ["-I", "/backend.py", "codex-official-" + action.rawValue])
            XCTAssertTrue(process.standardInput is FileHandle)
            XCTAssertTrue(process.standardError is FileHandle)
            XCTAssertEqual(process.standardOutput is Pipe, action == .status)
        }
    }

    func testEnvironmentExcludesSystemAuthAndGatewayOverrides() {
        let env = OfficialCodex.environment([
            "OPENAI_API_KEY": "secret", "OPENAI_BASE_URL": "https://custom.test",
            "CCH_API_KEY": "other", "CODEX_HOME": "/system", "PYTHONPATH": "/untrusted",
            "HTTPS_PROXY": "http://localhost:123", "PATH": "/usr/bin",
        ])
        XCTAssertEqual(env["HTTPS_PROXY"], "http://localhost:123")
        XCTAssertEqual(env["PATH"], "/usr/bin")
        for key in ["OPENAI_API_KEY", "OPENAI_BASE_URL", "CCH_API_KEY", "CODEX_HOME", "PYTHONPATH"] {
            XCTAssertNil(env[key])
        }
    }

    func testOfficialIsExclusiveToCodex() {
        let suite = "OfficialCodexTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("official", forKey: LaunchScope.sharedKey)
        XCTAssertEqual(LaunchScope.restore(from: defaults, client: .codex), .official)
        XCTAssertEqual(LaunchScope.restore(from: defaults, client: .claude), .workbench)
        XCTAssertEqual(LaunchScope.restore(from: defaults, client: .agy), .workbench)
    }

    func testLaunchAndResumeUseSeparateArgumentsWithoutGatewayOrModel() {
        let entry = LocalHistoryEntry(sessionID: "session", history_ref: "ref", client: "codex",
            title: "test", workspace: "/new project", model: "old", configured_model: nil,
            profile_id: OfficialCodex.profile.id, profile_name: OfficialCodex.profile.name,
            gateway: "", updated_at: 0, scope: "workbench", preview: nil)
        for history in [nil, entry] {
            let launch = OfficialCodex.launch(python: "/stub", script: "/backend.py",
                directory: entry.workspace, history: history, permissions: .restricted)
            XCTAssertEqual(launch.executable, "/stub")
            var expected = ["-I", "/backend.py", "codex-official-launch", "--workspace", entry.workspace,
                            "--permission-mode", "restricted"]
            if history != nil { expected += ["--history-ref", "ref", "--session-id", "session"] }
            XCTAssertEqual(launch.arguments, expected)
        }
    }
}
