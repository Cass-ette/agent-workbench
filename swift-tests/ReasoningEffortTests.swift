import Foundation
import XCTest
@testable import AgentWorkbench

final class ReasoningEffortTests: XCTestCase {
    func testLegacyEffortMigratesOnlyToOriginalRoute() {
        let old = ReasoningEffort.key(client: .agy, profile: "p", model: "m")
        let scoped = ReasoningEffort.key(client: .agy, profile: "p", model: "m", gateway: "https://one.test", agyProtocol: "genai")
        let first = ReasoningEffort.scoped([old: "high"], gateways: ["p": "https://one.test"], protocols: ["p": "genai"])
        XCTAssertEqual(first, [scoped: "high"])
        XCTAssertEqual(ReasoningEffort.scoped(first, gateways: ["p": "https://two.test"], protocols: [:]), first)
    }

    @MainActor
    func testDeclaredEffortsStayWithCatalogAndOverrideReference() async throws {
        let name = "Efforts." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let model = ManagerModel(modelDefaults: defaults) { _ in
            try JSONDecoder().decode(ModelResponse.self, from: Data(#"{"models":["deepseek-v4-pro","glm-5.3"],"effort_levels":{"deepseek-v4-pro":["low","high","max"],"glm-5.3":["high"]}}"#.utf8))
        }
        let gateway = "https://open.bigmodel.cn/api/v1"
        model.profiles = [KeyProfile(id: "p", name: "Test", gateway: gateway)]
        model.activeClient = .codex; model.selectedProfileID = "p"; model.gateway = gateway
        model.selectedModel = "glm-5.3"
        XCTAssertEqual(model.selectedEffortOptions.levels, ["default", "low", "high", "max"])
        await model.loadModels(for: "p")
        XCTAssertEqual(model.selectedEffortOptions.levels, ["default", "high"])
        model.selectedModel = "deepseek-v4-pro"
        XCTAssertEqual(model.selectedEffortOptions.levels, ["default", "low", "high", "max"])
        model.selectedReasoningEffort = "high"
        model.gateway = "https://other.test"
        XCTAssertEqual(model.selectedReasoningEffort, "default")
        XCTAssertEqual(model.selectedEffortOptions.levels, ReasoningEffort.levels)
        XCTAssertEqual(EffortOptions(client: .codex, gateway: gateway, model: "glm-5.3", declared: []).levels, ["default"])
    }

    func testNativeCommandsChangeOnlyEffortAndNeverSubmitOrClearDraft() {
        for level in ReasoningEffort.levels.dropFirst() {
            XCTAssertEqual(ReasoningEffort.command(client: .codex, level: level), "/model --reasoning=\(level)")
            XCTAssertEqual(ReasoningEffort.command(client: .claude, level: level), "/effort \(level)")
            XCTAssertFalse(ReasoningEffort.command(client: .codex, level: level)!.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) })
        }
        XCTAssertNil(ReasoningEffort.command(client: .codex, level: "high\n/model other"))
        XCTAssertEqual(ReasoningEffort.command(client: .claude, level: "default"), "/effort")
    }

    @MainActor
    func testStartupPreferencesAreScopedAndPersistWithoutChangingModel() {
        let name = "ReasoningTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let model = ManagerModel(modelDefaults: defaults)
        model.activeClient = .codex; model.selectedProfileID = "p-one"; model.selectedModel = "glm-5.3"
        XCTAssertEqual(model.selectedReasoningEffort, "default")
        model.selectedReasoningEffort = "high"
        XCTAssertEqual(model.selectedModel, "glm-5.3")
        model.activeClient = .claude
        XCTAssertEqual(model.selectedReasoningEffort, "default")
        model.activeClient = .codex; model.selectedModel = "other"
        XCTAssertEqual(model.selectedReasoningEffort, "default")
        let restored = ManagerModel(modelDefaults: defaults)
        restored.activeClient = .codex; restored.selectedProfileID = "p-one"; restored.selectedModel = "glm-5.3"
        XCTAssertEqual(restored.selectedReasoningEffort, "high")
        restored.selectedProfileID = "p-two"
        XCTAssertEqual(restored.selectedReasoningEffort, "default")
    }
}
