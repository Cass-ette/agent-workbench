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
}
