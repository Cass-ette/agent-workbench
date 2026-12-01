import XCTest
@testable import AgentWorkbench

final class AgentPermissionTests: XCTestCase {
    func testPrivacySettingsUseModernMacOSDeepLinksBeforeLegacyFallback() {
        XCTAssertEqual(SystemPrivacyPane.screenCapture.settingsURLs.first?.absoluteString,
                       "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture")
        XCTAssertEqual(SystemPrivacyPane.accessibility.settingsURLs.first?.absoluteString,
                       "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility")
        XCTAssertFalse(SystemPrivacyPane.screenCapture.settingsURLs.contains {
            $0.absoluteString.contains("LoginItems-Settings")
        })
        XCTAssertEqual(SystemPrivacyPane.screenCapture.settingsURLs.last?.absoluteString,
                       "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    func testLocalTerminalKeepsProxyButDoesNotCopyOtherClientCredentials() {
        let environment = agentNetworkEnvironment([
            "HTTPS_PROXY": "http://127.0.0.1:7890",
            "NO_PROXY": "build.test",
            "no_proxy": "build.test,.internal.test",
            "OPENAI_API_KEY": "must-not-forward",
            "ANTHROPIC_API_KEY": "must-not-forward",
        ])
        XCTAssertTrue(environment.contains("HTTPS_PROXY=http://127.0.0.1:7890"))
        XCTAssertTrue(environment.contains("NO_PROXY=127.0.0.1,localhost,::1,build.test,.internal.test"))
        XCTAssertTrue(environment.contains("no_proxy=127.0.0.1,localhost,::1,build.test,.internal.test"))
        XCTAssertFalse(environment.contains { $0.contains("must-not-forward") })
    }

    func testLegacyDangerousSettingsKeepAntigravityOnNativeApproval() throws {
        let legacy = Data(#"{"codex":"dangerous","claude":"dangerous"}"#.utf8)
        let saved = try JSONDecoder().decode(AgentPermissions.self, from: legacy)
        XCTAssertEqual(saved.mode(for: .codex), .dangerous)
        XCTAssertEqual(saved.mode(for: .claude), .dangerous)
        XCTAssertEqual(saved.mode(for: .agy), .standard)
        XCTAssertTrue(saved.hasMixedLegacyModes)
        XCTAssertFalse(saved.allDangerous)
    }

    func testSharedDangerousSwitchOverridesEveryClientAndRestoresNormalModesAfterReload() throws {
        var settings = AgentPermissions(codex: .restricted, claude: .full, agy: .restricted, bypassAll: true)
        settings = try JSONDecoder().decode(AgentPermissions.self, from: JSONEncoder().encode(settings))
        XCTAssertTrue(ClientKind.allCases.allSatisfy { settings.mode(for: $0) == .dangerous })
        XCTAssertTrue(settings.allDangerous)
        XCTAssertFalse(settings.hasMixedLegacyModes)
        settings.bypassAll = false
        XCTAssertEqual(settings.mode(for: .claude), .full)
        XCTAssertEqual(settings.mode(for: .codex), .restricted)
        XCTAssertEqual(settings.mode(for: .agy), .restricted)
    }

    func testSharedScopeMigratesFromLastActiveClientOnlyOnce() {
        let name = "LaunchScopeTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("system", forKey: "agy.scope")
        defaults.set("workbench", forKey: "launch.scope")
        XCTAssertEqual(LaunchScope.restore(from: defaults, client: .agy), .system)
        XCTAssertEqual(LaunchScope.restore(from: defaults, client: .claude), .system)
        defaults.set("workbench", forKey: LaunchScope.sharedKey)
        XCTAssertEqual(LaunchScope.restore(from: defaults, client: .agy), .workbench)
    }

    func testThreeClientsKeepIndependentPermissionSettings() throws {
        let selected = AgentPermissions(codex: .standard, claude: .full, agy: .restricted)
        let copy = try JSONDecoder().decode(AgentPermissions.self, from: JSONEncoder().encode(selected))
        XCTAssertEqual(copy.mode(for: .codex), .standard)
        XCTAssertEqual(copy.mode(for: .claude), .full)
        XCTAssertEqual(copy.mode(for: .agy), .restricted)
    }
}
