import Foundation
import XCTest
@testable import AgentWorkbench

final class WorkspaceTabsTests: XCTestCase {
    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func row(_ path: String, profile: String = "p-one", ref: String = "ref",
                     thread: String = "thread", client: String = "codex") -> LocalHistoryEntry {
        LocalHistoryEntry(sessionID: thread, history_ref: ref, client: client, title: "Review tests",
                          workspace: path, model: "m", configured_model: nil, profile_id: profile,
                          profile_name: "Lab API", gateway: "", updated_at: 1, scope: "workbench",
                          preview: nil, project_path: "研究/实验")
    }

    @MainActor func testIncrementalCrashSnapshotNeverSavesLaunchOrMessageData() async throws {
        let dir = try directory(), file = dir.appendingPathComponent("tabs.json")
        let first = ManagerModel()
        first.restoreTabLayout(at: file)
        let spec = TerminalLaunchSpec(executable: "/bin/bash", arguments: ["sensitive-command"],
                                      workspace: dir.path, environment: ["API_KEY=test-secret"])
        let session = TerminalSession(client: .codex, profile: nil, model: "m", workspace: dir.path,
                                      sessionMode: .resume, gateway: "https://private.test", launchSpec: spec,
                                      isGlobal: true, sourceHistoryRef: "exact", customTitle: "first user message")
        first.terminalSessions = [session]
        first.selectTerminal(session.id)
        first.showConversation(true, for: session)
        first.launchGlobal(client: .claude, directory: dir.path)
        let second = try XCTUnwrap(first.selectedTerminal)
        try await first.renameTerminal(second, title: "自定义名称", reference: nil)
        first.moveTerminal(second.id, relativeTo: session.id, after: false)
        let saved = try String(contentsOf: file, encoding: .utf8)
        for forbidden in ["sensitive-command", "API_KEY", "test-secret", "first user message", "private.test"] {
            XCTAssertFalse(saved.contains(forbidden))
        }
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let reopened = ManagerModel()
        reopened.restoreTabLayout(at: file)
        XCTAssertEqual(reopened.tabLayout.tabs.map(\.id), [second.id, session.id])
        XCTAssertEqual(reopened.tabLayout.selected, second.id)
        XCTAssertEqual(reopened.tabLayout.tabs.first?.title, "自定义名称")
        XCTAssertNotNil(reopened.tabLayout.tabs.first?.thread)
        XCTAssertEqual(reopened.tabLayout.tabs.last?.reference, "exact")
        XCTAssertEqual(reopened.tabLayout.tabs.last?.conversation, true)
        XCTAssertNil(reopened.selectedTerminalID)
        XCTAssertFalse(reopened.agentRunning)
        XCTAssertTrue(reopened.terminalSessions.isEmpty)
        reopened.closeTab(second.id)
        XCTAssertEqual(try WorkspaceTabs.read(file).tabs.map(\.id), [session.id])
        reopened.closeTab(session.id)
        XCTAssertTrue(try WorkspaceTabs.read(file).tabs.isEmpty)
        first.closeSession(second)
    }

    @MainActor func testClickRechecksHistoryAndReplacesOnlyOneSlotWithFreshInstance() async throws {
        let dir = try directory(), file = dir.appendingPathComponent("tabs.json")
        let script = dir.appendingPathComponent("mock.sh")
        let thread = UUID().uuidString.lowercased()
        let tab = WorkspaceTab(id: UUID(), client: .codex, workspace: dir.path, profileID: "global",
                               model: "系统配置", isGlobal: true, title: "My task", reference: "old", thread: thread, conversation: true)
        let other = WorkspaceTab(id: UUID(), client: .claude, workspace: dir.path, profileID: "p-gone",
                                 model: "m", isGlobal: false, conversation: false)
        try WorkspaceTabs(tabs: [tab, other], selected: other.id).write(file)
        let data = try JSONSerialization.data(withJSONObject: ["sessions": [
            ["id": thread, "history_ref": "old", "client": "codex", "title": "inferred", "workspace": dir.path,
             "model": "m", "profile_id": "global", "profile_name": "System", "gateway": "", "scope": "global", "updated_at": 1]
        ]])
        try """
        [ "$1" = history-list-global ] || exit 2
        cat <<'JSON'
        \(String(decoding: data, as: UTF8.self))
        JSON
        """.write(to: script, atomically: true, encoding: .utf8)
        let model = ManagerModel(backend: BackendClient(scriptURL: script, pythonPath: "/bin/sh"))
        model.restoreTabLayout(at: file)
        model.isLoading = false
        model.selectTab(other.id)
        while model.restoringTabID != nil { await Task.yield() }
        XCTAssertTrue(model.isStatusError)
        XCTAssertTrue(model.terminalSessions.isEmpty)
        model.selectTab(tab.id)
        model.selectTab(tab.id)
        while model.restoringTabID != nil { try await Task.sleep(for: .milliseconds(10)) }
        let live = try XCTUnwrap(model.selectedTerminal, model.statusMessage)
        XCTAssertEqual(model.terminalSessions.count, 1)
        XCTAssertNotEqual(live.id, tab.id)
        XCTAssertEqual(live.threadID, thread)
        XCTAssertEqual(live.title, "My task")
        XCTAssertTrue(live.launchSpec.arguments.last?.contains(thread) == true)
        XCTAssertTrue(model.conversationTabs.contains(live.id))
        XCTAssertEqual(try WorkspaceTabs.read(file).tabs.map(\.id), [live.id, other.id])
        model.closeSession(live)
        XCTAssertEqual(try WorkspaceTabs.read(file).tabs.map(\.id), [other.id])
    }

    func testResolutionNeverFallsBackToLatestOrCrossesScope() throws {
        let tab = WorkspaceTab(id: UUID(), client: .codex, workspace: "/tmp/a", profileID: "p-one",
                               model: "m", isGlobal: false, thread: "thread", conversation: true)
        let original = row(tab.workspace)
        var archived = original
        archived.archived = true
        let wrong = [row(tab.workspace, thread: "newer"), row(tab.workspace, profile: "p-two"),
                     row("/tmp/b"), row(tab.workspace, client: "claude"), archived]
        XCTAssertNil(tab.resolve(wrong))
        XCTAssertEqual(tab.resolve(wrong + [original]), original)
        XCTAssertNil(tab.resolve([original, row(tab.workspace, ref: "copy")]))
        var unbound = tab
        unbound.thread = nil
        XCTAssertNil(unbound.resolve([original]))
        let file = try directory().appendingPathComponent("tabs.json")
        try WorkspaceTabs(tabs: [tab, tab]).write(file)
        XCTAssertThrowsError(try WorkspaceTabs.read(file))
    }

    func testNavigationRespectsPinPathsCategoriesAndOpenTabs() {
        let left = "/client-a/web", right = "/client-b/web"
        let tab = WorkspaceTab(id: UUID(), client: .codex, workspace: right, profileID: "p-one",
                               model: "m", isGlobal: false, thread: "thread", conversation: false)
        var hidden = row("/archived")
        hidden.archived = true
        func groups(_ term: String, _ attention: Set<UUID>? = nil) -> [NavigatorProject] {
            NavigatorProject.groups(pinned: [left], recent: [right, left], tabs: [tab],
                history: [row(right), row(left, ref: "second", thread: "other"), hidden],
                profiles: [], query: term, attention: attention)
        }
        XCTAssertEqual(groups("").map(\.id), [left, right])
        XCTAssertEqual(groups("实验").map(\.id), [left, right])
        XCTAssertEqual(groups("client-b").first?.tabs.first?.id, tab.id)
        XCTAssertEqual(groups("client-b").first?.history.count, 0)
        XCTAssertEqual(groups("review").first?.history.first?.id, "second")
        XCTAssertTrue(groups("missing").isEmpty)
        XCTAssertEqual(groups("", [tab.id]).map(\.id), [right])
        XCTAssertTrue(groups("", []).isEmpty)
    }

    @MainActor func testInspectingAndEditingInactiveProfileDoesNotSwitchOrBorrowItsModels() async throws {
        let script = try directory().appendingPathComponent("profile.sh")
        try """
        [ "$1" = set-profile-gateway-stdin ] && [ "$3" = b ] || exit 2
        cat >/dev/null
        echo '{"name":"Renamed","gateway":"https://new.test","model_catalog_url":"","models":["other-model"]}'
        """.write(to: script, atomically: true, encoding: .utf8)
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ManagerModel(modelDefaults: defaults, backend: BackendClient(scriptURL: script, pythonPath: "/bin/sh"))
        let other = KeyProfile(id: "b", name: "B", gateway: "https://second.test", model_catalog_url: "https://second.test/list")
        model.profiles = [KeyProfile(id: "a", name: "A", gateway: "https://first.test"), other]
        model.selectedProfileID = "a"
        model.gateway = "https://first.test"
        model.models = ["first-model"]
        model.selectedModel = "first-model"
        model.showGatewaySettings(for: other)
        XCTAssertEqual(model.profileNameDraft, "B")
        XCTAssertEqual(model.gatewayDraft, other.gateway)
        XCTAssertEqual(model.modelCatalogURLDraft, other.model_catalog_url)
        XCTAssertFalse(model.readModelsOnSave)
        model.profileNameDraft = "Renamed"
        await model.saveGateway()
        XCTAssertEqual(model.profiles[1].name, "Renamed")
        XCTAssertEqual(model.profiles[1].id, "b")
        XCTAssertEqual(model.selectedProfileID, "a")
        XCTAssertEqual(model.gateway, "https://first.test")
        XCTAssertEqual(model.models, ["first-model"])
        XCTAssertEqual(model.selectedModel, "first-model")
    }

    @MainActor func testLoadModelsForForkDoesNotSwitchActiveProfileOrModel() async throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ManagerModel(modelDefaults: defaults, modelLoader: { profileID in
            if profileID == "alt" { return ModelResponse(models: ["alt-opus", "alt-sonnet"], gateway: "https://alt.test") }
            return ModelResponse(models: ["primary-model"], gateway: "https://primary.test")
        })
        model.profiles = [
            KeyProfile(id: "primary", name: "主配置", gateway: "https://primary.test"),
            KeyProfile(id: "alt", name: "备用中转", gateway: "https://alt.test"),
        ]
        model.selectedProfileID = "primary"
        model.gateway = "https://primary.test"
        model.models = ["primary-model"]
        model.selectedModel = "primary-model"

        let targetModels = try await model.loadModelsForFork(profileID: "alt")
        XCTAssertEqual(targetModels, ["alt-opus", "alt-sonnet"])
        XCTAssertEqual(model.selectedProfileID, "primary")
        XCTAssertEqual(model.gateway, "https://primary.test")
        XCTAssertEqual(model.models, ["primary-model"])
        XCTAssertEqual(model.selectedModel, "primary-model")
    }

    func testSessionAlertEventDetectsOnlyBackgroundTransitionsAndDotColors() {
        var idle = SessionActivity()
        XCTAssertEqual(idle.dotKind(running: true), .running)
        XCTAssertEqual(idle.dotKind(running: false), .ended)

        let msg = ConversationMessage(id: "m1", role: .assistant, text: "done", timestamp: Date(timeIntervalSince1970: 20))
        var replied = SessionActivity()
        replied.update(VerifiedTranscript(id: "t1", snapshot: ConversationSnapshot(messages: [msg], phase: .completed, lastActivity: nil, receivedInputs: [])),
                       openedAt: Date(timeIntervalSince1970: 10), viewed: false)
        XCTAssertEqual(replied.dotKind(running: true), .unread)
        XCTAssertNil(SessionAlertEvent.detect(previous: idle, current: replied, running: true, isForeground: true))
        XCTAssertEqual(SessionAlertEvent.detect(previous: idle, current: replied, running: true, isForeground: false), .newReply("m1"))
        XCTAssertNil(SessionAlertEvent.detect(previous: replied, current: replied, running: true, isForeground: false))

        var approval = SessionActivity()
        approval.update(VerifiedTranscript(id: "t1", snapshot: ConversationSnapshot(messages: [], phase: .awaitingApproval, lastActivity: nil, receivedInputs: [])),
                        openedAt: Date(timeIntervalSince1970: 10), viewed: false)
        XCTAssertEqual(approval.dotKind(running: true), .approval)
        XCTAssertEqual(SessionAlertEvent.detect(previous: idle, current: approval, running: true, isForeground: false), .awaitingApproval)

        var failed = SessionActivity()
        failed.update(VerifiedTranscript(id: "t1", snapshot: ConversationSnapshot(messages: [], phase: .failed, lastActivity: nil, receivedInputs: [])),
                      openedAt: Date(timeIntervalSince1970: 10), viewed: false)
        XCTAssertEqual(failed.dotKind(running: true), .failed)
        XCTAssertEqual(SessionAlertEvent.detect(previous: idle, current: failed, running: true, isForeground: false), .failed)
        idle.unread = false
    }

    @MainActor func testAutoTitleDisplaysAiNameWithoutSavingIntoBookmarksAndYieldsToManualRename() {
        let spec = TerminalLaunchSpec(executable: "/bin/zsh", arguments: [], workspace: "/tmp/demo", environment: [])
        let session = TerminalSession(client: .codex, profile: KeyProfile(id: "p1", name: "Main", gateway: "https://g.test"),
                                      model: "gpt-5", workspace: "/tmp/demo", sessionMode: .new, gateway: "https://g.test",
                                      launchSpec: spec)
        XCTAssertEqual(session.title, "Codex · gpt-5")
        XCTAssertNil(session.bookmarkTitle)

        session.setAutoTitle("查找未拆封实验数据的存放位置")
        XCTAssertEqual(session.title, "查找未拆封实验数据的存放位置")
        XCTAssertNil(session.bookmarkTitle)

        session.setTitle("手动自定义名称", reference: "ref1")
        session.setAutoTitle("新的 AI 概括")
        XCTAssertEqual(session.title, "手动自定义名称")
        XCTAssertEqual(session.bookmarkTitle, "手动自定义名称")
    }

    @MainActor func testThreadTreeNestsForkedBranchesUnderParentWithoutRedundancy() {
        let parent = row("/proj", ref: "ref-parent", thread: "id-parent")
        var child = row("/proj", ref: "ref-child", thread: "id-child")
        child.fork_source_ref = "ref-parent"
        child.fork_source_id = "id-parent"
        child.fork_source_title = parent.title
        child.fork_source_profile = "GLM"
        var grand = row("/proj", ref: "ref-grand", thread: "id-grand")
        grand.fork_source_ref = "ref-child"
        grand.fork_source_title = child.title
        var orphan = row("/proj", ref: "ref-orphan", thread: "id-orphan")
        orphan.fork_source_ref = "missing-ref"
        orphan.fork_source_title = "Deleted"

        let project = NavigatorProject(id: "/proj", tabs: [], history: [parent, orphan, child, grand])
        let tree = project.threadTree(sessions: [], allHistory: [parent, orphan, child, grand])
        XCTAssertEqual(tree.map(\.id), ["hist:ref-parent", "hist:ref-child", "hist:ref-grand", "hist:ref-orphan"])
        XCTAssertEqual(tree.map(\.depth), [0, 1, 2, 0])
        XCTAssertEqual(tree.map(\.nestedUnderParent), [false, true, true, false])
        XCTAssertEqual(tree.map(\.isFork), [false, true, true, true])
        XCTAssertEqual(RelativeTimeLabel.format(timestamp: 1000, now: Date(timeIntervalSince1970: 1030)), "刚刚")
        XCTAssertEqual(RelativeTimeLabel.format(timestamp: 1000, now: Date(timeIntervalSince1970: 1300)), "5m")
        XCTAssertEqual(RelativeTimeLabel.format(timestamp: 1000, now: Date(timeIntervalSince1970: 8200)), "2h")
    }

    func testNavigatorSupportsHidingReorderingAndThreadProjectAssignment() {
        let a = row("/work/alpha", ref: "ref-a", thread: "t-a")
        let b = row("/work/beta", ref: "ref-b", thread: "t-b")
        let c = row("/work/gamma", ref: "ref-c", thread: "t-c")

        // Reorder projects via drag
        let reordered = NavigatorProject.reorderProjects(
            visible: ["/work/alpha", "/work/beta", "/work/gamma"],
            savedOrder: [],
            source: "/work/gamma",
            target: "/work/alpha"
        )
        XCTAssertEqual(reordered, ["/work/gamma", "/work/alpha", "/work/beta"])

        // Hide /work/beta and drag thread ref-b onto /work/alpha while preserving original workspace
        let keyB = NavigatorProject.threadAssignmentKey(ref: b.history_ref, threadID: b.sessionID)!
        let groups = NavigatorProject.groups(
            pinned: [],
            recent: ["/work/alpha", "/work/beta", "/work/gamma"],
            tabs: [],
            history: [a, b, c],
            profiles: [],
            query: "",
            attention: nil,
            customOrder: reordered,
            hidden: ["/work/beta"],
            assignments: [keyB: "/work/alpha"]
        )
        XCTAssertEqual(groups.map(\.id), ["/work/gamma", "/work/alpha"])
        let alpha = groups.first { $0.id == "/work/alpha" }!
        XCTAssertEqual(Set(alpha.history.map(\.history_ref)), Set(["ref-a", "ref-b"]))
        XCTAssertEqual(alpha.history.first { $0.history_ref == "ref-b" }?.workspace, "/work/beta")
    }

    func testRouteSimulatorHandlesWhitelistAliasFailoverAndNeverRetries400() {
        let route = RouteConfig(
            id: "route-sim",
            name: "Claude 主备",
            protocolName: "anthropic",
            rules: [
                RouteRule(
                    id: "r-haiku",
                    label: "轻量",
                    match_pattern: "claude-haiku-*",
                    nodes: [RouteNode(id: "n-fast", profile_id: "p-fast", allowed_models: ["claude-haiku-4-5"])]
                ),
                RouteRule(
                    id: "r-main",
                    label: "主力",
                    match_pattern: "*",
                    nodes: [
                        RouteNode(id: "n-1", profile_id: "p-1", allowed_models: ["claude-opus-4-6"]),
                        RouteNode(id: "n-2", profile_id: "p-2", allowed_models: [], model_map: ["claude-opus-4-6": "anthropic/claude-opus-4.6"]),
                    ]
                ),
            ]
        )
        let names = ["p-fast": "极速", "p-1": "主力中转", "p-2": "备用 API"]

        // 402 on n-1 -> fails over to n-2 with alias rewrite
        let sim402 = RouteSimulator.simulate(route: route, requestedModel: "claude-opus-4-6", faults: ["n-1": .http(402)], profileNames: names)
        XCTAssertEqual(sim402.matchedRuleID, "r-main")
        XCTAssertEqual(sim402.finalNodeID, "n-2")
        XCTAssertEqual(sim402.finalModel, "anthropic/claude-opus-4.6")
        XCTAssertEqual(sim402.step(for: "n-1")?.status, .tripped)
        XCTAssertEqual(sim402.step(for: "n-1")?.cooldownSec, 1800)

        // 400 on n-1 -> stops immediately without failing over
        let sim400 = RouteSimulator.simulate(route: route, requestedModel: "claude-opus-4-6", faults: ["n-1": .http(400)], profileNames: names)
        XCTAssertNil(sim400.finalNodeID)
        XCTAssertEqual(sim400.step(for: "n-1")?.status, .errorStop)

        // Non-whitelisted model skips n-1 and lands directly on n-2
        let simSkip = RouteSimulator.simulate(route: route, requestedModel: "claude-sonnet-4-6", faults: [:], profileNames: names)
        XCTAssertEqual(simSkip.step(for: "n-1")?.status, .skippedModel)
        XCTAssertEqual(simSkip.finalNodeID, "n-2")

        // Haiku matches dedicated rule
        let simHaiku = RouteSimulator.simulate(route: route, requestedModel: "claude-haiku-4-5", faults: [:], profileNames: names)
        XCTAssertEqual(simHaiku.matchedRuleID, "r-haiku")
        XCTAssertEqual(simHaiku.finalNodeID, "n-fast")
    }
}
