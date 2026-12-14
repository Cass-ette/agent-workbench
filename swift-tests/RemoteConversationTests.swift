import AppKit
import SwiftTerm
import XCTest
@testable import AgentWorkbench

final class RemoteConversationTests: XCTestCase {
    func testRevisionIsBoundToTheTabAndOnlyIncludesPublicMessages() throws {
        let opened = Date(timeIntervalSince1970: 100)
        var snapshot = ConversationSnapshot()
        func page(_ tab: String, _ revision: String = "") throws -> [String: Any] {
            try RemoteConversation.response(sessionID: tab, transcript: VerifiedTranscript(id: "private-rollout", snapshot: snapshot),
                                            openedAt: opened, ifRevision: revision)
        }
        let none = try RemoteConversation.response(sessionID: "a", transcript: nil, openedAt: opened)
        XCTAssertEqual(none["available"] as? Bool, false)
        XCTAssertNil(none["messages"])
        for i in 0..<80 {
            snapshot.messages.append(ConversationMessage(id: "private-rollout:\(i)", role: .assistant, text: String(i),
                timestamp: opened.addingTimeInterval(-1)))
        }
        XCTAssertNil(try page("a")["reply_id"])
        snapshot.messages.append(ConversationMessage(id: "private-rollout:80", role: .assistant, text: "你好", timestamp: opened))
        let current = try page("a")
        let revision = try XCTUnwrap(current["revision"] as? String)
        let messages = try XCTUnwrap(current["messages"] as? [[String: String]])
        XCTAssertEqual(messages.count, 64)
        XCTAssertEqual(messages.first?["text"], "17")
        XCTAssertEqual(messages.last, ["role": "assistant", "text": "你好"])
        XCTAssertEqual(current["truncated"] as? Bool, true)
        XCTAssertNotNil(current["reply_id"])
        XCTAssertFalse(String(describing: current).contains("private-rollout"))
        let unchanged = try page("a", revision)
        XCTAssertEqual(unchanged["unchanged"] as? Bool, true)
        XCTAssertNil(unchanged["messages"])
        XCTAssertNotNil(try page("b", revision)["messages"])
        snapshot.phase = .completed
        XCTAssertNotEqual(try page("a", revision)["revision"] as? String, revision)
        let text = String(repeating: "中文", count: 2500)
        snapshot.messages = (0..<5).map { ConversationMessage(id: String($0), role: .user, text: text, timestamp: nil) }
        let bounded = try XCTUnwrap(try page("a")["messages"] as? [[String: String]])
        XCTAssertEqual(bounded.count, 3)
        XCTAssertTrue(bounded.allSatisfy { $0["text"] == text })
    }

    @MainActor
    func testOnlyTheControllingDeviceCanQueueOnTheVerifiedLiveRevision() async throws {
        let spec = TerminalLaunchSpec(executable: "/bin/cat", arguments: [], workspace: NSTemporaryDirectory(), environment: [])
        let session = TerminalSession(client: .codex, profile: nil, model: "test", workspace: spec.workspace,
                                      sessionMode: .resume, gateway: "", launchSpec: spec)
        let view = FileDropTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 400), options: TerminalOptions())
        session.control.attach(view)
        view.startProcess(executable: spec.executable, args: [], environment: ["TERM=xterm-256color"])
        defer { session.stop() }
        let terminal = try XCTUnwrap(TranscriptRequest(session))
        let owner = UUID().uuidString, other = UUID().uuidString
        let id = UUID().uuidString, thread = UUID().uuidString.lowercased()
        var request = ["client_id": owner, "session_id": session.id.uuidString, "input_id": id, "text": "保留文本\n第二行"]
        var activity = SessionActivity()
        func update(_ phase: ConversationPhase = .working, live: Bool? = true,
                    threadID: String = "", turn: String? = nil, received: [String] = []) {
            let active = threadID.isEmpty ? thread : threadID
            let current = VerifiedTranscript(id: active, snapshot: .init(phase: phase, interruptedTurnID: turn,
                                                                         receivedInputs: received))
            session.conversation.observe(current)
            activity.update(current, openedAt: session.openedAt, viewed: true)
            activity.watch = .init(instance: session.id, pid: terminal.pid, target: .init(path: "/fixture", id: active, live: live))
        }
        func read() async throws -> [String: Any] {
            try await RemoteConversation.handle(request, sending: false, session: session, activity: activity) { _ in
                XCTFail("Reading a conversation must never enqueue"); throw CancellationError()
            }
        }
        func reject() async {
            do {
                _ = try await RemoteConversation.handle(request, sending: true, session: session, activity: activity) { _ in
                    XCTFail("Invalid submission reached the backend"); throw CancellationError()
                }
                XCTFail("Expected rejection")
            } catch {}
        }
        update()
        let readOnly = try await read()
        XCTAssertEqual(readOnly["can_send"] as? Bool, false)
        session.control.replay.claim(owner)
        let writable = try await read()
        XCTAssertEqual(writable["can_send"] as? Bool, true)
        XCTAssertNotEqual(writable["revision"] as? String, readOnly["revision"] as? String)
        request["revision"] = writable["revision"] as? String
        request["client_id"] = other
        await reject()
        request["client_id"] = owner
        update(live: nil)
        await reject()
        update(.awaitingApproval)
        await reject()
        update(.awaitingReply)
        await reject()
        update(threadID: UUID().uuidString)
        await reject()
        update()
        for bad in [" ", "a\0", String(repeating: "中", count: 5500)] {
            request["text"] = bad
            await reject()
        }
        request["text"] = "保留文本\n第二行"
        session.conversation.draft = request["text"]!
        let result = try await RemoteConversation.handle(request, sending: true, session: session, activity: activity) { input in
            XCTAssertEqual(input.require_live, true)
            XCTAssertEqual(input.terminal.instance, session.id.uuidString)
            XCTAssertEqual(input.terminal.pid, terminal.pid)
            XCTAssertEqual(input.thread_id, thread)
            XCTAssertEqual(input.input_id, id.lowercased())
            XCTAssertEqual(input.text, "保留文本\n第二行")
            await reject()
            return .init(thread_id: thread, input_id: input.input_id, queue_notice: "等待确认")
        }
        XCTAssertEqual(result["input_id"] as? String, id)
        XCTAssertEqual(result["session_id"] as? String, session.id.uuidString)
        XCTAssertEqual(result["queued"] as? Bool, true)
        XCTAssertEqual(result["notice"] as? String, "等待确认")
        XCTAssertEqual(session.conversation.draft, "保留文本\n第二行")
        XCTAssertEqual(session.conversation.queued.count, 1)
        await reject()
        update(received: [id.lowercased()])
        update()
        await reject()
        update(.interrupted, turn: "old")
        let page = try await read()
        request["input_id"] = UUID().uuidString
        request["revision"] = page["revision"] as? String
        update(.interrupted, turn: "new")
        await reject()
        let latest = try await read()
        request["revision"] = latest["revision"] as? String
        let previousID = UUID().uuidString.lowercased()
        do {
            _ = try await RemoteConversation.handle(request, sending: true, session: session, activity: activity) { input in
                XCTAssertEqual(input.interrupted_turn_id, "new")
                return .init(thread_id: thread, input_id: input.input_id,
                             paused_head: .init(input_id: previousID, text: "原待发消息"))
            }
            XCTFail("The new input was not enqueued")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("未发送"))
        }
        XCTAssertEqual(session.conversation.draft, "保留文本\n第二行")
        XCTAssertEqual(session.conversation.pausedInput?.id, previousID)
        let paused = try await read()
        XCTAssertEqual(paused["can_send"] as? Bool, false)
        XCTAssertFalse(String(describing: paused).contains("原待发消息"))
        session.processDidExit(0)
        await reject()
    }
}
