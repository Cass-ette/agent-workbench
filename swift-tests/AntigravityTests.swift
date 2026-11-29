import XCTest
@testable import AgentWorkbench

final class AntigravityTests: XCTestCase {
    func testNativeHistoryRecognizesIDsAndPreservesTitle() throws {
        let id = UUID().uuidString.lowercased()
        let text = """
        Saved conversations: 1 (total 4.5 KB)
        ID                                    SIZE      MODIFIED          STATUS  TITLE
        \(id)  4.5 KB    2026-11-29 10:20  idle    Compare two papers
        """
        let records = try AntigravityCLI.parseList(text)
        XCTAssertEqual(records, [AgyConversation(id: id, modified: "2026-11-29 10:20", status: "idle", title: "Compare two papers")])
        XCTAssertThrowsError(try AntigravityCLI.parseList("Unsupported format"))
    }
}
