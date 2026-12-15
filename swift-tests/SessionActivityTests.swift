import AppKit
import SwiftTerm
import XCTest
@testable import AgentWorkbench

final class SessionActivityTests: XCTestCase {
    func testUnreadRequiresANewMessageAndIsSeparateFromApprovalAndExit() {
        let opened = Date()
        var activity = SessionActivity()
        func refresh(_ id: String, _ time: Date, _ phase: ConversationPhase, viewed: Bool = false) {
            let message = ConversationMessage(id: id, role: .assistant, text: "reply", timestamp: time)
            let snapshot = ConversationSnapshot(messages: [message], phase: phase, lastActivity: opened.addingTimeInterval(10))
            activity.update(VerifiedTranscript(id: "original", snapshot: snapshot), openedAt: opened, viewed: viewed)
        }
        refresh("before", opened.addingTimeInterval(-60), .working)
        XCTAssertFalse(activity.needsAttention)
        refresh("after", opened, .completed)
        XCTAssertTrue(activity.unread)
        XCTAssertEqual(activity.label(running: true), "本轮结束")
        XCTAssertEqual(activity.label(running: false), "终端已退出")
        refresh("after", opened, .awaitingApproval, viewed: true)
        XCTAssertFalse(activity.unread)
        XCTAssertTrue(activity.needsAttention)
        refresh("after", opened, .completed)
        XCTAssertFalse(activity.needsAttention)
        activity.update(nil, openedAt: opened, viewed: false)
        XCTAssertNil(activity.transcript)
        XCTAssertEqual(activity.label(running: true), "终端已打开")
    }

    @MainActor
    func testSwitchViewsPreservesTwoRunningPTYsAndTheirInputTargets() async throws {
        let model = ManagerModel()
        let cwd = NSTemporaryDirectory()
        func session() -> TerminalSession {
            let spec = TerminalLaunchSpec(executable: "/bin/cat", arguments: [], workspace: cwd, environment: ["TERM=xterm-256color"])
            let session = TerminalSession(client: .codex, profile: nil, model: "test", workspace: cwd,
                                          sessionMode: .new, gateway: "", launchSpec: spec, isGlobal: true)
            let view = FileDropTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 400), options: TerminalOptions())
            session.control.attach(view)
            view.startProcess(executable: spec.executable, args: spec.arguments, environment: spec.environment)
            return session
        }
        let first = session(), second = session()
        defer { first.stop(); second.stop() }
        model.terminalSessions = [first, second]
        let a = try XCTUnwrap(first.control.existingView)
        let b = try XCTUnwrap(second.control.existingView)
        let pids = [a.process.shellPid, b.process.shellPid]
        let firstThread = UUID().uuidString.lowercased()
        first.conversation.observe(.init(id: firstThread, snapshot: .init()))
        first.conversation.draft = "第一条\n继续核对"
        XCTAssertTrue(pids.allSatisfy { $0 > 1 })
        XCTAssertNotEqual(pids.first, pids.last)
        model.selectTerminal(first.id)
        first.control.replay.claim("phone")
        for _ in 0..<4 {
            model.showConversation(true, for: first)
            XCTAssertTrue(model.viewingConversation)
            XCTAssertEqual(first.conversation.draft, "第一条\n继续核对")
            XCTAssertFalse(a.isSelectedForInput)
            XCTAssertFalse(a.registeredDraggedTypes.contains(.fileURL))
            XCTAssertFalse(first.control.insertNativeCommand("hidden"))
            model.showInteraction(true, for: first)
            XCTAssertTrue(a.isSelectedForInput)
            XCTAssertFalse(first.control.sendVisibleKey(.enter))
            XCTAssertTrue(first.control.replay.hasRemoteControl)
            XCTAssertEqual(first.conversation.draft, "第一条\n继续核对")
            model.showInteraction(false, for: first)
            XCTAssertFalse(a.isSelectedForInput)
            XCTAssertFalse(first.control.sendVisibleKey(.escape))
            model.selectTerminal(second.id)
            XCTAssertFalse(model.viewingConversation)
            XCTAssertTrue(second.conversation.draft.isEmpty)
            XCTAssertTrue(b.isSelectedForInput)
            XCTAssertFalse(a.isSelectedForInput)
            model.selectTerminal(first.id)
            XCTAssertFalse(a.isSelectedForInput)
            XCTAssertFalse(b.isSelectedForInput)
            model.showConversation(false, for: first)
            XCTAssertTrue(a.isSelectedForInput)
            XCTAssertTrue(first.control.replay.hasRemoteControl)
        }
        XCTAssertEqual([a.process.shellPid, b.process.shellPid], pids)
        XCTAssertEqual(model.terminalSessions.count, 2)
        XCTAssertEqual(first.control.replay.snapshot(after: 0, client: "")["after"] as? Int, 0)
    }

    @MainActor
    func testQueueOnlyForBoundThreadAndKeepNewerDraftAndNewThreadIsolated() async throws {
        let directory = NSTemporaryDirectory()
        let spec = TerminalLaunchSpec(executable: "/bin/cat", arguments: [], workspace: directory, environment: [])
        let session = TerminalSession(client: .codex, profile: nil, model: "test", workspace: directory,
                                      sessionMode: .resume, gateway: "", launchSpec: spec)
        let view = FileDropTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 400), options: TerminalOptions())
        session.control.attach(view)
        view.startProcess(executable: spec.executable, args: [], environment: ["TERM=xterm-256color"])
        defer { session.stop() }
        let row = try XCTUnwrap(TranscriptRequest(session))
        let chat = session.conversation
        let a = UUID().uuidString.lowercased(), b = UUID().uuidString.lowercased()
        chat.observe(.init(id: a, snapshot: .init(phase: .working)))
        chat.draft = "  \n"
        XCTAssertFalse(chat.canSend)
        chat.draft = "继续\n分析"
        await chat.submit(to: row, thread: b) { _ in XCTFail("wrong thread"); throw CancellationError() }
        await chat.submit(to: row, thread: a) { request in
            XCTAssertEqual(request.terminal.instance, session.id.uuidString)
            XCTAssertEqual(request.thread_id, a)
            XCTAssertEqual(request.text, chat.draft)
            XCTAssertFalse(chat.canSend)
            await chat.submit(to: row, thread: a) { _ in XCTFail("duplicate"); throw CancellationError() }
            chat.draft = "下一条"
            return .init(thread_id: a, input_id: request.input_id)
        }
        XCTAssertEqual(chat.draft, "下一条")
        let token = try XCTUnwrap(chat.queued.first?.input_id)
        XCTAssertEqual(chat.queued.count, 1)
        chat.observe(.init(id: a, snapshot: .init(receivedInputs: [token])))
        XCTAssertTrue(chat.queued.isEmpty)
        await chat.submit(to: row, thread: a) { .init(thread_id: b, input_id: $0.input_id) }
        XCTAssertFalse(chat.error.isEmpty)
        XCTAssertEqual(chat.draft, "下一条")
        await chat.submit(to: row, thread: a) { request in
            chat.observe(.init(id: b, snapshot: .init()))
            XCTAssertTrue(chat.draft.isEmpty)
            chat.draft = "新的对话"
            return .init(thread_id: a, input_id: request.input_id)
        }
        XCTAssertTrue(chat.queued.isEmpty)
        XCTAssertEqual(chat.draft, "新的对话")
        XCTAssertFalse(chat.pending)
        XCTAssertTrue(chat.error.isEmpty)
        XCTAssertEqual(session.control.replay.snapshot(after: 0, client: "")["after"] as? Int, 0)
    }

    @MainActor
    func testRolloutAcknowledgementBeforeLostReceiptPreservesOnlyNewerDraft() async throws {
        let spec = TerminalLaunchSpec(executable: "/bin/cat", arguments: [], workspace: NSTemporaryDirectory(), environment: [])
        let session = TerminalSession(client: .codex, profile: nil, model: "test", workspace: spec.workspace,
                                      sessionMode: .resume, gateway: "", launchSpec: spec)
        let view = FileDropTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 400), options: TerminalOptions())
        session.control.attach(view)
        view.startProcess(executable: spec.executable, args: [], environment: ["TERM=xterm-256color"])
        defer { session.stop() }
        let row = try XCTUnwrap(TranscriptRequest(session))
        let chat = session.conversation
        let thread = UUID().uuidString.lowercased()
        chat.observe(.init(id: thread, snapshot: .init(phase: .working)))
        for newer in ["", "后续草稿"] {
            chat.draft = "已收到的消息"
            await chat.submit(to: row, thread: thread) { input in
                chat.observe(.init(id: thread, snapshot: .init(receivedInputs: [input.input_id])))
                if !newer.isEmpty { chat.draft = newer }
                throw URLError(.networkConnectionLost)
            }
            XCTAssertEqual(chat.draft, newer)
            XCTAssertTrue(chat.error.isEmpty)
            XCTAssertTrue(chat.queued.isEmpty)
            XCTAssertFalse(chat.pending)
        }
        chat.draft = "未确认的消息"
        await chat.submit(to: row, thread: thread) { _ in throw URLError(.networkConnectionLost) }
        XCTAssertEqual(chat.draft, "未确认的消息")
        XCTAssertFalse(chat.error.isEmpty)
    }

    @MainActor
    func testInterruptedQueueStartsOnlyTheOriginalHeadOnExplicitAction() async throws {
        let spec = TerminalLaunchSpec(executable: "/bin/cat", arguments: [], workspace: NSTemporaryDirectory(), environment: [])
        let session = TerminalSession(client: .codex, profile: nil, model: "test", workspace: spec.workspace,
                                      sessionMode: .resume, gateway: "", launchSpec: spec)
        let view = FileDropTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 400), options: TerminalOptions())
        session.control.attach(view)
        view.startProcess(executable: spec.executable, args: [], environment: ["TERM=xterm-256color"])
        defer { session.stop() }
        let row = try XCTUnwrap(TranscriptRequest(session))
        let chat = session.conversation
        let thread = UUID().uuidString.lowercased()
        chat.observe(.init(id: thread, snapshot: .init(phase: .working)))
        for text in ["继续", "第二条"] {
            chat.draft = text
            await chat.submit(to: row, thread: thread) { request in
                XCTAssertNil(request.interrupted_turn_id)
                return .init(thread_id: thread, input_id: request.input_id)
            }
        }
        let head = try XCTUnwrap(chat.queued.first)
        chat.observe(.init(id: thread, snapshot: .init(phase: .interrupted, interruptedTurnID: "stopped")))
        let paused = try XCTUnwrap(chat.pausedInput)
        XCTAssertEqual(paused.id, head.input_id)
        XCTAssertNil(chat.starting)
        chat.draft = "保留草稿"
        XCTAssertFalse(chat.canSend)
        await chat.submit(to: row, thread: thread) { _ in XCTFail("Duplicate add"); throw CancellationError() }
        await chat.submit(to: row, thread: thread, resume: paused) { request in
            XCTAssertEqual(request.input_id, head.input_id)
            XCTAssertEqual(request.text, head.text)
            XCTAssertEqual(request.interrupted_turn_id, "stopped")
            await chat.submit(to: row, thread: thread, resume: paused) { _ in XCTFail("Double click"); throw CancellationError() }
            return .init(thread_id: thread, input_id: request.input_id)
        }
        XCTAssertEqual(chat.starting, paused)
        XCTAssertEqual(chat.draft, "保留草稿")
        XCTAssertEqual(chat.queued.count, 2)
        await chat.submit(to: row, thread: thread, resume: paused) { _ in XCTFail("Already started"); throw CancellationError() }
        chat.observe(.init(id: thread, snapshot: .init(phase: .working, receivedInputs: [head.input_id])))
        XCTAssertNil(chat.pausedInput)
        XCTAssertNil(chat.starting)
        XCTAssertTrue(chat.canSend)
        XCTAssertEqual(chat.queued.map(\.text), ["第二条"])
        chat.observe(.init(id: thread, snapshot: .init(phase: .interrupted, interruptedTurnID: "later")))
        await chat.submit(to: row, thread: thread, resume: paused) { _ in XCTFail("Stale button"); throw CancellationError() }
        XCTAssertNil(chat.starting)
    }

    @MainActor
    func testNewInputAfterInterruptionKeepsReceiptOrPriorHeadAndDraft() async throws {
        let spec = TerminalLaunchSpec(executable: "/bin/cat", arguments: [], workspace: NSTemporaryDirectory(), environment: [])
        let session = TerminalSession(client: .codex, profile: nil, model: "test", workspace: spec.workspace,
                                      sessionMode: .resume, gateway: "", launchSpec: spec)
        let view = FileDropTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 400), options: TerminalOptions())
        session.control.attach(view)
        view.startProcess(executable: spec.executable, args: [], environment: ["TERM=xterm-256color"])
        defer { session.stop() }
        let row = try XCTUnwrap(TranscriptRequest(session))
        let chat = session.conversation
        let thread = UUID().uuidString.lowercased()
        chat.observe(.init(id: thread, snapshot: .init(phase: .interrupted)))
        chat.draft = "继续"
        await chat.submit(to: row, thread: thread) { request in
            XCTAssertEqual(request.interrupted_turn_id, "unknown")
            return .init(thread_id: thread, input_id: request.input_id, queue_notice: "无法确认启动")
        }
        XCTAssertTrue(chat.draft.isEmpty)
        XCTAssertEqual(chat.queued.count, 1)
        XCTAssertEqual(chat.queueNotice, "无法确认启动")
        XCTAssertNil(chat.starting)
        let id = try XCTUnwrap(chat.pausedInput?.id)
        chat.observe(.init(id: thread, snapshot: .init(phase: .working, receivedInputs: [id])))
        XCTAssertNil(chat.queueNotice)
        XCTAssertTrue(chat.queued.isEmpty)

        chat.observe(.init(id: thread, snapshot: .init(phase: .interrupted, interruptedTurnID: "new")))
        chat.draft = "新输入"
        let old = UUID().uuidString.lowercased()
        await chat.submit(to: row, thread: thread) { request in
            XCTAssertEqual(request.interrupted_turn_id, "new")
            let data = Data("""
            {"thread_id":"\(thread)","input_id":"\(request.input_id)","queue_notice":"已暂停",
             "paused_head":{"input_id":"\(old)","text":"先前的消息"}}
            """.utf8)
            return try JSONDecoder().decode(TerminalConversation.Receipt.self, from: data)
        }
        XCTAssertEqual(chat.draft, "新输入")
        XCTAssertEqual(chat.queueNotice, "已暂停")
        XCTAssertEqual(chat.queued.map(\.text), ["先前的消息"])
        XCTAssertFalse(chat.canSend)
        let head = try XCTUnwrap(chat.pausedInput)
        await chat.submit(to: row, thread: thread, resume: head) { request in
            XCTAssertEqual(request.input_id, old)
            chat.observe(.init(id: thread, snapshot: .init(phase: .working, receivedInputs: [old])))
            return .init(thread_id: thread, input_id: request.input_id, queue_notice: "消息已经开始")
        }
        XCTAssertTrue(chat.queued.isEmpty)
        XCTAssertNil(chat.queueNotice)
        XCTAssertTrue(chat.canSend)
        XCTAssertEqual(chat.draft, "新输入")
    }

    @MainActor
    func testVisibleTranscriptReceivesAppendAndReceiptWithoutAnotherScan() async throws {
        let monitor = TranscriptMonitor()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let target = TranscriptTarget(path: file.path, id: "current")
        let watch = TranscriptWatch(instance: UUID(), pid: 123, target: target)
        let key = watch.instance.uuidString
        try Data("{\"type\":\"session_meta\",\"payload\":{\"id\":\"current\"}}\n".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        try writer.seekToEnd()
        let initial = await monitor.read([key: target])
        XCTAssertTrue(initial[key]?.snapshot.messages.isEmpty == true)
        let token = UUID().uuidString.lowercased()
        var latest: VerifiedTranscript?
        let follower = Task {
            await monitor.follow(watch) { latest = $0 }
        }
        defer { follower.cancel() }
        for _ in 0..<200 where latest == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(latest?.id, target.id)
        let updates = """
        {"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","client_id":"\(token)"}}}
        {"type":"event_msg","payload":{"type":"agent_message","message":"新回复"}}

        """
        try writer.write(contentsOf: Data(updates.utf8))
        for _ in 0..<200 where latest?.snapshot.receivedInputs.isEmpty == true {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(latest?.snapshot.receivedInputs, [token])
        XCTAssertEqual(latest?.snapshot.messages.map(\.text), ["新回复"])
        let replacement = """
        {"type":"session_meta","payload":{"id":"current"}}
        {"type":"event_msg","payload":{"type":"agent_message","message":"替换后"}}

        """
        try Data(replacement.utf8).write(to: file, options: .atomic)
        for _ in 0..<200 where latest != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(latest, "A replaced file must be verified again before display")
        follower.cancel()
        await follower.value
        let rebound = await monitor.read([key: target])
        XCTAssertEqual(rebound[key]?.snapshot.messages.map(\.text), ["替换后"])
    }

    @MainActor
    func testReaderIsScopedToInstanceAndDropsMismatchedSnapshots() async throws {
        let monitor = TranscriptMonitor()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func target(_ id: String) throws -> TranscriptTarget {
            let file = folder.appendingPathComponent(id + ".jsonl")
            let records = """
            {"type":"session_meta","payload":{"id":"\(id)"}}
            {"type":"event_msg","payload":{"type":"agent_message","message":"\(id)"}}

            """
            try Data(records.utf8).write(to: file)
            return TranscriptTarget(path: file.path, id: id)
        }
        let a = try target("first"), b = try target("second")
        let both = await monitor.read(["tab1": a, "tab2": b])
        XCTAssertEqual(both["tab1"]?.snapshot.messages.first?.text, "first")
        XCTAssertEqual(both["tab2"]?.snapshot.messages.first?.text, "second")
        let invalid = await monitor.read(["tab1": TranscriptTarget(path: b.path, id: a.id)])
        XCTAssertTrue(invalid.isEmpty)
        let fresh = await monitor.read(["tab1": b])
        XCTAssertEqual(fresh["tab1"]?.snapshot.messages.map(\.text), ["second"])
    }
}
