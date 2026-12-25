import Foundation
import XCTest
@testable import AgentWorkbench

final class GitWorkspaceTests: XCTestCase {
    private func makeRepo() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wb-git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        for args in [
            ["init", "-b", "main"],
            ["config", "user.email", "test@workbench.local"],
            ["config", "user.name", "Workbench Test"],
        ] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = dir
            try p.run(); p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }
        try "line1\nline2\n".write(to: dir.appendingPathComponent("hello.txt"), atomically: true, encoding: .utf8)
        for args in [["add", "hello.txt"], ["commit", "-m", "initial"]] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = dir
            try p.run(); p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }
        return dir
    }

    func testStatusDiffRevertAndFileListWorkSafely() throws {
        let repo = try makeRepo()
        try "line1\nchanged\nline3\n".write(to: repo.appendingPathComponent("hello.txt"), atomically: true, encoding: .utf8)
        try "# draft\nbody\n".write(to: repo.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)

        let status = try GitWorkspace.status(workspace: repo.path)
        XCTAssertTrue(status.isRepo)
        XCTAssertEqual(status.branch, "main")
        XCTAssertFalse(status.isWorktree)
        XCTAssertEqual(status.files.count, 2)
        XCTAssertTrue(status.files.contains { $0.path == "hello.txt" && $0.status == "modified" && $0.added == 2 && $0.removed == 1 })
        XCTAssertTrue(status.files.contains { $0.path == "notes.md" && $0.status == "untracked" })

        let diff = try GitWorkspace.fileDiff(workspace: repo.path, path: "hello.txt")
        XCTAssertTrue(diff.diff.contains("-line2") && diff.diff.contains("+changed"))
        let untrackedDiff = try GitWorkspace.fileDiff(workspace: repo.path, path: "notes.md")
        XCTAssertTrue(untrackedDiff.diff.contains("+# draft"))

        XCTAssertThrowsError(try GitWorkspace.fileDiff(workspace: repo.path, path: "../secret"))
        XCTAssertThrowsError(try GitWorkspace.revertFile(workspace: repo.path, path: "../secret", untracked: false))

        XCTAssertEqual(GitWorkspace.listFiles(workspace: repo.path, query: "not"), ["notes.md"])

        try GitWorkspace.revertFile(workspace: repo.path, path: "hello.txt", untracked: false)
        try GitWorkspace.revertFile(workspace: repo.path, path: "notes.md", untracked: true)
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("hello.txt"), encoding: .utf8), "line1\nline2\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent("notes.md").path))
        XCTAssertTrue(try GitWorkspace.status(workspace: repo.path).files.isEmpty)
    }

    func testWorktreesIsolateAndRefuseDirtyOrMainRemoval() throws {
        let repo = try makeRepo()
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("wb-wt-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }

        XCTAssertThrowsError(try GitWorkspace.createWorktree(workspace: repo.path, name: "../bad", baseDirectory: base))
        XCTAssertThrowsError(try GitWorkspace.createWorktree(workspace: repo.path, name: "-flag", baseDirectory: base))

        let wt = try GitWorkspace.createWorktree(workspace: repo.path, name: "feature-a", baseDirectory: base)
        XCTAssertEqual(wt.branch, "wt/feature-a")
        XCTAssertFalse(wt.isMain)
        XCTAssertFalse(wt.dirty)

        let wtStatus = try GitWorkspace.status(workspace: wt.path)
        XCTAssertTrue(wtStatus.isWorktree)
        XCTAssertEqual(wtStatus.branch, "wt/feature-a")

        try "agent edit\n".write(to: URL(fileURLWithPath: wt.path).appendingPathComponent("hello.txt"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try GitWorkspace.removeWorktree(workspace: repo.path, targetPath: wt.path))
        XCTAssertThrowsError(try GitWorkspace.removeWorktree(workspace: repo.path, targetPath: repo.path))

        try GitWorkspace.revertFile(workspace: wt.path, path: "hello.txt", untracked: false)
        try GitWorkspace.removeWorktree(workspace: repo.path, targetPath: wt.path)
        XCTAssertEqual(try GitWorkspace.listWorktrees(workspace: repo.path).count, 1)
    }
}
