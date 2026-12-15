import Foundation
import XCTest
@testable import AgentWorkbench

final class ConversationFileTests: XCTestCase {
    func testDestinationsPreserveWebQueriesAndDecodeDocumentNamesOnce() throws {
        let web = "https://example.org/p?q=%23#L12"
        XCTAssertEqual(ChatLink(web), .web(try XCTUnwrap(URL(string: web))))
        XCTAssertEqual(ChatLink("file:///docs/a%23b+%2520.md?view=1#L8"), .file("/docs/a#b+%20.md"))
        XCTAssertEqual(ChatLink("docs/%E8%8D%89%E6%A1%88%201.md#L7"), .file("docs/草案 1.md"))
        for raw in ["javascript:alert(1)", "data:text/plain,Hello", "custom://abc", "//host/a.md",
                    "file://host/tmp/a.md", "https://user@example.com", "https:///nohost",
                    "http://", "file:////server/docs/example.md", "%00.md", "a%ZZ.md", "#top"] {
            XCTAssertNil(ChatLink(raw), raw)
        }
    }

    func testProjectPreviewIsBoundToWorkspaceAndReturnsOnlyTextAndName() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("ideas")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let name = "草案 +%20.md", file = dir.appendingPathComponent(name)
        let text = "## 两个问题\n\n- **异常性** 和 $x^2$"
        try Data(text.utf8).write(to: file)
        for path in ["ideas/" + name, "./ideas/" + name, file.path] {
            XCTAssertEqual(try ConversationFile.remotePreview(workspace: root.path, path: path),
                           ["name": name, "text": text])
        }
        try fm.createSymbolicLink(at: root.appendingPathComponent("redirect"), withDestinationURL: dir)
        try fm.createSymbolicLink(at: root.appendingPathComponent("alias.md"), withDestinationURL: file)
        for path in ["alias.md", "redirect/" + name, "../" + root.lastPathComponent + "/ideas/" + name,
                     root.path + "-other/ideas/" + name, file.path, "ideas/" + name + "\0"] {
            let workspace = path == file.path ? dir.appendingPathComponent("other").path : root.path
            XCTAssertThrowsError(try ConversationFile.remotePreview(workspace: workspace, path: path))
        }
        try fm.linkItem(at: file, to: root.appendingPathComponent("hard.md"))
        XCTAssertThrowsError(try ConversationFile.remotePreview(workspace: root.path, path: "hard.md"))
    }

    func testTextLimitsAndLocalOnlyReveal() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let limit = 256 * 1024
        for (path, data) in [("empty.txt", Data()), ("max.csv", Data(repeating: 65, count: limit)),
                             ("large.md", Data(repeating: 65, count: limit + 1)), ("binary.txt", Data([0])),
                             ("encoding.txt", Data([255])), ("action.sh", Data()), ("password.txt", Data()),
                             (".hidden.md", Data())] {
            try data.write(to: root.appendingPathComponent(path))
            if path == "max.csv" || path == "empty.txt" {
                XCTAssertEqual(try ConversationFile.remotePreview(workspace: root.path, path: path)["text"]?.utf8.count, data.count)
            } else {
                XCTAssertThrowsError(try ConversationFile.remotePreview(workspace: root.path, path: path))
            }
        }
        let script = try ConversationFile.read(workspace: root.path, path: "action.sh", allowReveal: true)
        XCTAssertNil(script.text)
    }
}
