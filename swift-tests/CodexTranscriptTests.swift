import Foundation
import XCTest
@testable import AgentWorkbench

final class CodexTranscriptTests: XCTestCase {
    private let sessionID = UUID().uuidString.lowercased()
    private var reader = CodexTranscriptReader()
    private var url: URL!

    override func setUpWithError() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        url = folder.appendingPathComponent("session.jsonl")
        try header(sessionID).write(to: url)
    }

    private func header(_ id: String) -> Data {
        Data("{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(id)\"}}\n".utf8)
    }

    private func append(_ text: String) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    private func read() throws -> ConversationSnapshot {
        try reader.read(url: url, sessionID: sessionID)
    }

    func testQueuedMessageIsAcknowledgedOnceEvenWhenItsResponseItemArrivesFirst() throws {
        let token = UUID().uuidString.lowercased()
        try append("""
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"q"}}
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"继续核对"}]}}
        {"type":"event_msg","payload":{"type":"item_completed","turn_id":"q","item":{"type":"UserMessage","client_id":"\(token)","content":[{"type":"text","text":"继续核对"}]}}}
        {"type":"event_msg","payload":{"type":"item_completed","turn_id":"q","item":{"type":"AgentMessage","content":[{"type":"Text","text":"好的"}]}}}
        {"type":"event_msg","payload":{"type":"task_complete","turn_id":"q"}}

        """)
        let snapshot = try read()
        XCTAssertEqual(snapshot.receivedInputs, [token])
        XCTAssertEqual(snapshot.chatDisplay.messages.map(\.text), ["继续核对", "好的"])
        XCTAssertEqual(snapshot.chatDisplay.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(snapshot.phase, .completed)
        XCTAssertEqual(try read(), snapshot)
    }

    func testImageReceiptSurvivesLargeRolloutWithoutRetainingBase64() throws {
        let token = UUID().uuidString.lowercased()
        try append("{\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\",\"message\":\"开头\"}}\n")
        _ = try read()
        let data = String(repeating: "a", count: 5 * 1024 * 1024)
        try append("""
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"q"}}
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_image","image_url":"data:image/png;base64,\(data)"},{"type":"input_text","text":"📷 原图.png"}]}}
        {"type":"event_msg","payload":{"type":"item_completed","turn_id":"q","item":{"type":"UserMessage","client_id":"\(token)","content":[{"type":"image","url":"data:image/png;base64,\(data)"},{"type":"text","text":"📷 原图.png"}]}}}
        {"type":"event_msg","payload":{"type":"task_complete","turn_id":"q"}}

        """)
        let result = try read()
        XCTAssertEqual(result.receivedInputs, [token])
        XCTAssertEqual(result.messages.map(\.text), ["开头", "📷 原图.png"])
        XCTAssertEqual(result.phase, .completed)
        XCTAssertEqual(try read(), result)
    }

    func testLegacyRowsAndIncrementalRead() throws {
        try append("""
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"A"}}
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"你好"}]}}
        {"type":"event_msg","payload":{"type":"user_message","message":"你好"}}
        {"type":"event_msg","payload":{"type":"agent_message","message":"处理中"}}
        {"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"处理中"}]}}
        {"type":"event_msg","payload":{"type":"task_complete","turn_id":"B"}}
        {"type":"event_msg","payload":{"type":"agent_message","message":"未
        """)
        let first = try read()
        XCTAssertEqual(first.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(first.messages.map(\.text), ["你好", "处理中"])
        XCTAssertEqual(first.phase, .working)
        XCTAssertEqual(try read(), first)
        try append("完成\"}}\n")
        try append("""
        {"type":"event_msg","timestamp":"2026-11-19T10:00:00.345Z","payload":{"type":"task_complete","turn_id":"A","last_agent_message":"未完成"}}

        """)
        let second = try read()
        XCTAssertEqual(second.messages.map(\.text), ["你好", "处理中", "未完成"])
        XCTAssertEqual(Array(second.messages.prefix(2)), first.messages)
        XCTAssertEqual(second.phase, .completed)
        XCTAssertNotNil(second.lastActivity)
        XCTAssertEqual(try read(), second)
    }

    func testPaginatedItemsAndExplicitTerminalEvents() throws {
        try append("""
        {"type":"event_msg","payload":{"type":"turn_started"}}
        {"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"text","text":"继续"}]}}}
        {"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","content":[{"type":"Text","text":"回答"}]}}}
        {"type":"event_msg","payload":{"type":"turn_complete","error":{"message":"failed"}}}

        """)
        let first = try read()
        XCTAssertEqual(first.messages.map(\.text), ["继续", "回答"])
        XCTAssertEqual(first.phase, .failed)
        try append("""
        {"type":"event_msg","payload":{"type":"turn_started"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"继续"}}
        {"type":"event_msg","payload":{"type":"turn_aborted"}}

        """)
        XCTAssertEqual(try read().phase, .interrupted)
        let legacyStop = try XCTUnwrap(read().interruptedTurnID)
        XCTAssertTrue(legacyStop.hasPrefix("offset-"))
        try append("{\"type\":\"event_msg\",\"payload\":{\"type\":\"turn_aborted\"}}\n")
        XCTAssertNotEqual(try read().interruptedTurnID, legacyStop)
        XCTAssertEqual(try read().messages.map(\.text), ["继续", "回答", "继续"])
        try append("{\"type\":\"event_msg\",\"payload\":{\"type\":\"thread_rolled_back\",\"num_turns\":1}}\n")
        XCTAssertEqual(try read().messages, first.messages)
        XCTAssertEqual(try read().phase, .unknown)
    }

    func testOnlyTheCurrentInterruptedTurnCanBeResumed() throws {
        try append("""
        {"type":"event_msg","payload":{"type":"task_started","turn_id":"A"}}
        {"type":"event_msg","payload":{"type":"turn_aborted","turn_id":"other"}}

        """)
        XCTAssertNil(try read().interruptedTurnID)
        try append("{\"type\":\"event_msg\",\"payload\":{\"type\":\"turn_aborted\",\"turn_id\":\"A\"}}\n")
        XCTAssertEqual(try read().interruptedTurnID, "A")
        try append("""
        {"type":"event_msg","payload":{"type":"turn_started","turn_id":"B"}}
        {"type":"event_msg","payload":{"type":"turn_aborted","turn_id":"A"}}

        """)
        XCTAssertNil(try read().interruptedTurnID)
        XCTAssertEqual(try read().phase, .working)
    }

    func testNoInternalRowsOrGuessedStatus() throws {
        try append("""
        {"type":"response_item","payload":{"role":"user","content":"# AGENTS.md instructions"}}
        {"type":"response_item","payload":{"role":"user","content":"<environment_context>private</environment_context>"}}
        {"type":"response_item","payload":{"role":"developer","content":"private"}}
        {"type":"response_item","payload":{"role":"assistant","content":"private","hidden":true}}
        {"type":"response_item","payload":{"type":"reasoning","role":"assistant","content":"private"}}
        {"type":"event_msg","payload":{"type":"item_completed","item":{"type":"FunctionCallOutput","text":"private"}}}
        {"type":"response_item","payload":{"role":"assistant","content":[{"type":"reasoning","text":"private"},{"type":"output_text","text":"需要审批？"}]}}
        {"type":"event_msg","payload":{"type":"agent_reasoning","message":"private"}}
        broken line
        {"type":"response_item","payload":{"message":{"role":"user","content":"继续"}}}

        """)
        let result = try read()
        XCTAssertEqual(result.messages.map(\.text), ["需要审批？", "继续"])
        XCTAssertEqual(result.phase, .unknown)
    }

    func testDifferentSessionInSameFolderCannotLeakRows() throws {
        try append("{\"type\":\"event_msg\",\"payload\":{\"type\":\"agent_message\",\"message\":\"A\"}}\n")
        XCTAssertEqual(try read().messages.map(\.text), ["A"])
        let sibling = url.deletingLastPathComponent().appendingPathComponent("other.jsonl")
        let other = UUID().uuidString.lowercased()
        try header(other).write(to: sibling)
        XCTAssertThrowsError(try reader.read(url: sibling, sessionID: sessionID))
        XCTAssertEqual(try reader.read(url: sibling, sessionID: other).messages, [])
        let link = sibling.appendingPathExtension("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sibling)
        XCTAssertThrowsError(try reader.read(url: link, sessionID: other))
        try header(sessionID).write(to: url)
        XCTAssertTrue(try read().messages.isEmpty)
        try append(String(decoding: header(other), as: UTF8.self))
        XCTAssertThrowsError(try read())
    }

    func testRewrittenHeaderAndUnicodeTruncation() throws {
        let reply = String(repeating: "新", count: 6_000)
        try append("{\"type\":\"event_msg\",\"payload\":{\"type\":\"agent_message\",\"message\":\"\(reply)\"}}\n")
        let result = try read()
        let text = try XCTUnwrap(result.messages.first?.text)
        XCTAssertTrue(text.hasSuffix("新…"))
        XCTAssertFalse(text.contains("�"))
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: header(UUID().uuidString.lowercased()))
        try handle.close()
        XCTAssertThrowsError(try read())
    }

    func testBoundedTailKeepsRecentMessagesAndSkipsHugeToolOutput() throws {
        try append(String(repeating: "x", count: 9 * 1024 * 1024) + "\n")
        let line = "{\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\",\"message\":\"again\"}}\n"
        try append(String(repeating: line, count: 220))
        let result = try read()
        XCTAssertEqual(result.messages.count, 200)
        XCTAssertEqual(Set(result.messages.map(\.id)).count, 200)
        XCTAssertEqual(try read(), result)
    }
}
