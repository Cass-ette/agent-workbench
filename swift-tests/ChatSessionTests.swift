import XCTest
@testable import AgentWorkbench

final class ChatSessionTests: XCTestCase {
    func testReadingPositionSurvivesTemporaryEmptyLayoutAndFollowsOnlyAtEnd() {
        let position = ChatReadingPosition()
        XCTAssertEqual(position.target(maximum: 500), 500)
        position.record(180, maximum: 500)
        position.record(0, maximum: 0)
        XCTAssertEqual(position.target(maximum: 0), 0)
        XCTAssertEqual(position.target(maximum: 800), 180)
        position.record(800, maximum: 800)
        XCTAssertEqual(position.target(maximum: 900), 900)
    }

    func testLocalResumeCommandOnlyQuotesLauncherAndOpaqueIdentifiers() throws {
        let id = UUID().uuidString.lowercased()
        let entry = LocalHistoryEntry(sessionID: id, history_ref: String(repeating: "a", count: 32), client: "codex",
            title: "not for shell", workspace: "/private/test $(cmd)", model: "model", configured_model: nil,
            profile_id: "example", profile_name: "sensitive", gateway: "test.invalid", updated_at: 0,
            scope: "workbench", preview: nil)
        let command = try CodexResumeCommand.make(python: "/bin/python", script: "/dir's name/agent.py",
                                                   entry: entry, terminalPID: 450)
        XCTAssertEqual(command, "'/bin/python' -I '/dir'\\''s name/agent.py' codex-open --session-id \(id) --history-ref \(entry.history_ref) --terminal-pid 450")
        XCTAssertThrowsError(try CodexResumeCommand.make(python: "/bin/python", script: "/dir\nagent.py",
                                                          entry: entry, terminalPID: nil))
    }

    func testNarrowCommandsAndStaleIDs() throws {
        var state = ChatSnapshot()
        let id = UUID().uuidString
        let send = ChatAction.send(id: id, text: "你好\n世界")
        XCTAssertThrowsError(try send.line(for: state))
        state.phase = .idle
        XCTAssertThrowsError(try send.line(for: state))
        state.thread_id = "thread"
        let message = try send.line(for: state)
        XCTAssertEqual(message.filter { $0 == 10 }.count, 1)
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: message) as? [String: Any])
        XCTAssertEqual(try ChatAction.parse(value), send)
        XCTAssertThrowsError(try ChatAction.send(id: id, text: String(repeating: "文", count: 5462)).line(for: state))
        XCTAssertThrowsError(try ChatAction.send(id: id, text: " \n ").line(for: state))
        XCTAssertThrowsError(try ChatAction.parse(["action": "turn/start", "threadId": "other"]))
        XCTAssertThrowsError(try ChatAction.parse(["action": "decision", "request_id": "x", "allow": 1]))
        XCTAssertThrowsError(try ChatAction.parse(["action": "decision", "request_id": "x", "allow": "false"]))
        state.phase = .approval
        state.approval = .init(id: "fresh", command: "test", reason: "")
        state.turn_id = "now"
        XCTAssertThrowsError(try send.line(for: state))
        XCTAssertThrowsError(try ChatAction.stop(turn: "previous").line(for: state))
        XCTAssertThrowsError(try ChatAction.decision(request: "stale", allow: true).line(for: state))
        XCTAssertNoThrow(try ChatAction.stop(turn: "now").line(for: state))
        XCTAssertNoThrow(try ChatAction.decision(request: "fresh", allow: false).line(for: state))
        state.closed = true
        XCTAssertThrowsError(try ChatAction.decision(request: "fresh", allow: true).line(for: state))
    }

    func testFencedCodeAndUnfinishedDelta() {
        let fence = String(repeating: "\u{60}", count: 3)
        XCTAssertEqual(ChatMarkdown.blocks("中文 **示例**\n\n\(fence)swift\nlet a = 3\n\(fence)\n\nok\n\(fence)diff\n+改动"), [
            .init(language: nil, text: "中文 **示例**"),
            .init(language: "swift", text: "let a = 3"),
            .init(language: nil, text: "ok"),
            .init(language: "diff", text: "+改动")
        ])
    }

    func testChatProcessArguments() {
        let custom = TerminalLaunchSpec(executable: "/stub", arguments: ["/script", "codex-launch", "--model", "a ; b"],
                                        workspace: "/tmp", environment: ["HOME=/tmp", "HTTPS_PROXY=http://example.test/x=y"])
        XCTAssertEqual(custom.chatProcess().arguments, ["-I", "/script", "codex-launch", "--model", "a ; b", "--chat"])
        XCTAssertEqual(custom.chatProcess().environment?["HTTPS_PROXY"], "http://example.test/x=y")
        let official = OfficialCodex.launch(python: "/stub", script: "/script", directory: "/tmp",
                                           history: nil, permissions: .restricted)
        let process = official.chatProcess()
        XCTAssertEqual(process.arguments, official.arguments + ["--chat"])
        XCTAssertFalse(official.arguments.contains("--chat"))
        XCTAssertNil(process.environment?["CCH_API_KEY"])
        XCTAssertNil(process.environment?["OPENAI_API_KEY"])
    }

    /// Exercise both directions through the actual backend --chat entry point.
    /// The only CLI in the fixture is an offline stub in a private temporary HOME.
    @MainActor func testRemoteApprovalLocalInterruptAndSameThread() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let tool = home.appendingPathComponent(".local/bin/codex")
        try FileManager.default.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let script = #"""
        #!/usr/bin/python3
        import sys, json
        if sys.argv[-2:] == ["login", "status"]:
            print("Logged in using ChatGPT")
            sys.exit(0)
        assert sys.argv[1:4] == ["app-server", "--listen", "stdio://"]
        def write(**packet):
            print(json.dumps(packet, ensure_ascii=False), flush=True)
        def event(method, **params):
            write(method=method, params=dict(threadId="test-thread", turnId="turn", **params))
        for line in sys.stdin:
            msg = json.loads(line)
            method = msg.get("method")
            if method == "initialized": continue
            if method == "initialize":
                write(id=msg["id"], result={})
            elif method == "thread/start":
                write(id=msg["id"], result=dict(thread=dict(id="test-thread"), model="test-model",
                    sandbox=dict(type="workspaceWrite",networkAccess=False), approvalPolicy="on-request"))
            elif method == "turn/start":
                assert msg["params"]["threadId"] == "test-thread"
                write(id=msg["id"], result=dict(turn=dict(id="turn")))
                if msg["params"]["input"][0]["text"] == "校验\n文件":
                    write(method="item/commandExecution/requestApproval", id=500,
                           params=dict(threadId="test-thread",turnId="turn",command="example",reason="检查"))
            elif method == "turn/interrupt":
                write(id=msg["id"], result={})
                event("turn/completed", turn=dict(id="turn",status="interrupted"))
            elif msg["id"] == 500:
                assert msg["result"]["decision"] == "accept"
                event("item/agentMessage/delta", itemId="reply", delta="检查完成")
                event("turn/diff/updated", diff="+新增")
                event("turn/completed", turn=dict(id="turn",status="completed"))
        """#
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let backend = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("backend/workbench_backend.py")
        let spec = OfficialCodex.launch(python: "/usr/bin/python3", script: backend.path, directory: home.path,
                                        history: nil, permissions: .restricted)
        let process = spec.chatProcess()
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        let tab = TerminalSession(client: .codex, profile: OfficialCodex.profile, model: "ChatGPT",
                                  workspace: home.path, sessionMode: .new, gateway: "", launchSpec: spec,
                                  permissions: AgentPermissionMode.restricted.label(for: .codex), interactiveChat: true)
        let chat = try XCTUnwrap(tab.chat)
        var exit: Int32?
        try chat.start(process: process) { exit = $0 }
        defer { tab.stop() }
        func wait(_ predicate: () -> Bool) async throws {
            for _ in 0..<300 {
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("No expected update. \(chat.localError) \(chat.snapshot.error)")
        }
        try await wait { chat.snapshot.canSend || exit != nil }
        XCTAssertNil(exit)
        XCTAssertEqual(chat.snapshot.model, "test-model")
        XCTAssertNil(TranscriptRequest(tab))
        let entry = LocalHistoryEntry(sessionID: "test-thread", history_ref: "from-history", client: "codex",
            title: "existing", workspace: home.path, model: "model", configured_model: nil,
            profile_id: OfficialCodex.profile.id, profile_name: "test", gateway: "", updated_at: 0,
            scope: "workbench", preview: nil)
        XCTAssertTrue(tab.owns(entry))
        let id = tab.id.uuidString
        let phone = UUID().uuidString
        let tablet = UUID().uuidString
        let send = ["action": "send", "input_id": UUID().uuidString, "text": "校验\n文件"]
        do {
            _ = try await chat.remote(send, sessionID: id, client: phone)
            XCTFail("observer wrote")
        } catch {}
        let claimed = try await chat.remote(["action": "claim"], sessionID: id, client: phone)
        XCTAssertEqual(claimed["can_write"] as? Bool, true)
        let viewer = try await chat.remote(["action": "state", "read_only": true], sessionID: id, client: phone)
        XCTAssertEqual(viewer["can_write"] as? Bool, false)
        chat.draft = "本地草稿"
        _ = try await chat.remote(send, sessionID: id, client: phone)
        try await wait { chat.snapshot.phase == .approval }
        XCTAssertNotNil(chat.terminalBlocker)
        let approval = try XCTUnwrap(chat.snapshot.approval)
        let decision: [String: Any] = ["action": "decision", "request_id": approval.id, "allow": true]
        _ = try await chat.remote(["action": "claim"], sessionID: id, client: tablet)
        do {
            _ = try await chat.remote(decision, sessionID: id, client: phone)
            XCTFail("old owner wrote")
        } catch {}
        _ = try await chat.remote(decision, sessionID: id, client: tablet)
        try await wait { chat.snapshot.phase == .idle }
        XCTAssertEqual(chat.snapshot.messages.map(\.text), ["校验\n文件", "检查完成"])
        XCTAssertEqual(chat.snapshot.diff, "+新增")
        XCTAssertEqual(chat.draft, "本地草稿")
        chat.perform(.send(id: UUID().uuidString, text: chat.draft))
        try await wait { chat.snapshot.canStop }
        XCTAssertFalse(chat.lease.hasRemoteControl)
        XCTAssertEqual(chat.draft, "")
        XCTAssertEqual(chat.snapshot.diff, "")
        chat.perform(.stop(turn: chat.snapshot.turn_id))
        try await wait { chat.snapshot.phase == .interrupted }
        XCTAssertTrue(chat.snapshot.canSend)
        XCTAssertEqual(chat.snapshot.messages.count, 3)
        XCTAssertNil(chat.terminalBlocker)
        XCTAssertThrowsError(try tab.resumedTerminal(history: entry, turn: "stale", mode: .restricted))
        XCTAssertThrowsError(try tab.resumedTerminal(history: entry, turn: "turn", mode: .full))
        let next = try tab.resumedTerminal(history: entry, turn: "turn", mode: .restricted)
        XCTAssertNil(next.chat)
        XCTAssertNotEqual(next.id, tab.id)
        XCTAssertEqual(next.sourceHistoryRef, entry.history_ref)
        XCTAssertEqual(next.launchSpec.arguments.suffix(4), ["--session-id", "test-thread", "--finished-turn", "turn"])
        chat.perform(.send(id: UUID().uuidString, text: "第一轮"))
        try await wait { chat.snapshot.canStop }
        chat.draft = "晚点处理"
        chat.enqueueDraft()
        chat.draft = "立即改方向"
        chat.enqueueDraft(interrupt: true)
        chat.draft = "立即改方向"
        try await wait { chat.snapshot.canStop && chat.snapshot.messages.last?.text == "立即改方向" }
        XCTAssertEqual(chat.queued.map(\.text), ["晚点处理"])
        XCTAssertEqual(chat.draft, "立即改方向")
        chat.perform(.stop(turn: chat.snapshot.turn_id))
        try await wait { chat.snapshot.phase == .interrupted }
        XCTAssertTrue(chat.queuePaused)
        XCTAssertNotNil(chat.terminalBlocker)
        chat.removeQueued(chat.queued[0].id)
        XCTAssertFalse(chat.queuePaused)
        chat.draft = ""
        chat.attachments = [.init(path: "/draft", kind: .file)]
        XCTAssertNotNil(chat.terminalBlocker)
        XCTAssertThrowsError(try tab.resumedTerminal(history: entry, turn: "turn", mode: .restricted))
        tab.stop()
        try await wait { exit != nil }
        XCTAssertEqual(exit, 0)
        XCTAssertTrue(chat.snapshot.closed)
    }

    func testActivityClassificationAndAtFileMention() {
        let items = [
            ChatActivityItem.classify("执行 swift test"),
            ChatActivityItem.classify("修改 Sources/AgentWorkbench/ChatPane.swift"),
            ChatActivityItem.classify("读取 README.md"),
            ChatActivityItem.classify("grep -rn Foo Sources/"),
            ChatActivityItem.classify("其他步骤"),
        ]
        XCTAssertEqual(items.map(\.kind), [.command, .edit, .read, .search, .other])
        XCTAssertEqual(ChatActivityItem.summary(of: items), "编辑 1 · 命令 1 · 读取 1 · 搜索 1")

        XCTAssertNil(ChatAtMention.extract(from: "email user@example.com"))
        XCTAssertNil(ChatAtMention.extract(from: "hello world"))
        let mention = ChatAtMention.extract(from: "查看 @Sources/Chat")
        XCTAssertEqual(mention?.query, "Sources/Chat")
        XCTAssertEqual(mention?.applying(path: "Sources/AgentWorkbench/ChatPane.swift", to: "查看 @Sources/Chat"),
                       "查看 @Sources/AgentWorkbench/ChatPane.swift ")
    }
}
