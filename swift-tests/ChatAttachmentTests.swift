import AppKit
import SwiftTerm
import XCTest
@testable import AgentWorkbench

final class ChatAttachmentTests: XCTestCase {
    private func fixture() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    @MainActor
    func testPasteboardSeparatesTextScreenshotsAndFilesWithoutSubmitting() throws {
        let root = try fixture()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("普通文字", forType: .string)
        XCTAssertNil(try ChatAttachment.pasted(board, into: [], directory: root))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 3,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        board.clearContents()
        board.setData(try XCTUnwrap(bitmap.tiffRepresentation), forType: .tiff)
        let files = try XCTUnwrap(ChatAttachment.pasted(board, into: [], directory: root))
        let image = try XCTUnwrap(files.first)
        XCTAssertEqual(image.kind, .image)
        XCTAssertNotNil(image.thumbnail())
        let file = root.appendingPathComponent("样本 1.md")
        try Data("报告".utf8).write(to: file)
        board.clearContents()
        board.writeObjects([file as NSURL])
        let both = try XCTUnwrap(ChatAttachment.pasted(board, into: files, directory: root))
        XCTAssertEqual(both.map(\.kind), [.image, .file])
        XCTAssertEqual(try ChatAttachment.adding([file], to: both), both)
        let action = ChatAction.send(id: UUID().uuidString, text: "", attachments: both)
        let state = ChatSnapshot(phase: .idle, thread_id: "thread")
        let packet = try action.line(for: state)
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: packet) as? [String: Any])
        var rejected = state
        rejected.rejected_input_id = try XCTUnwrap(value["input_id"] as? String)
        XCTAssertTrue(action.acknowledged(by: rejected))
        XCTAssertFalse(action.acknowledged(by: state))
        XCTAssertEqual(rejected.last_input_id, "")
        XCTAssertEqual(value["text"] as? String, "")
        let inputs = try XCTUnwrap(value["attachments"] as? [[String: String]])
        XCTAssertEqual(inputs.first?["path"], image.path)
        XCTAssertEqual(inputs.last?["path"], file.path)
        XCTAssertEqual(inputs.map { $0["kind"] }, ["image", "file"])
        XCTAssertFalse(String(decoding: packet, as: UTF8.self).contains("报告"))
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try action.line(for: state))
    }

    func testInvalidSelectionIsRejectedAsABatch() throws {
        let root = try fixture()
        let files = try (1...9).map { index in
            let file = root.appendingPathComponent("\(index).txt")
            try Data("test".utf8).write(to: file)
            return file
        }
        XCTAssertThrowsError(try ChatAttachment.adding(files, to: []))
        XCTAssertThrowsError(try ChatAttachment.local(root))
        let alias = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: files[0])
        XCTAssertThrowsError(try ChatAttachment.local(alias))
        let image = root.appendingPathComponent("fake.png")
        try Data("test".utf8).write(to: image)
        XCTAssertThrowsError(try ChatAttachment.local(image))
        let handle = try FileHandle(forWritingTo: files[0])
        try handle.truncate(atOffset: UInt64(ChatAttachment.maxBytes + 1))
        try handle.close()
        XCTAssertThrowsError(try ChatAttachment.local(files[0]))
    }

    @MainActor
    func testRemoteInputsResolveOnlyCompletedUploadsInThisTabForThisDevice() throws {
        let store = RemoteAttachments(root: try fixture())
        let id = UUID().uuidString, session = UUID().uuidString, owner = UUID().uuidString
        func resolve(_ tab: String, _ client: String) throws -> [ChatAttachment] {
            try RemoteAttachments.resolve(["attachment_ids": [id]], store: store, session: tab, owner: client)
        }
        var request: [String: Any] = ["name": "样本.txt", "size": 4, "upload_id": id,
                                      "data": Data("ab".utf8).base64EncodedString(), "offset": 0]
        _ = try store.receive(request, session: session, owner: owner)
        XCTAssertThrowsError(try resolve(session, owner))
        request["offset"] = 2
        _ = try store.receive(request, session: session, owner: owner)
        XCTAssertThrowsError(try resolve(session, "other"))
        XCTAssertThrowsError(try resolve("other", owner))
        let received = try resolve(session, owner)
        XCTAssertEqual(received.map(\.kind), [.file])
        XCTAssertThrowsError(try RemoteAttachments.resolve(["attachments": [["path": "/not-an-upload"]]],
            store: store, session: session, owner: owner))
        XCTAssertThrowsError(try RemoteAttachments.resolve(["attachment_ids": [id, id]], store: store, session: session, owner: owner))
        store.cancel(id: id, session: session, owner: owner)
        XCTAssertThrowsError(try resolve(session, owner))
    }

    @MainActor
    func testQueuePreservesAttachmentDraftAndRestartsOnlyOriginalEntry() async throws {
        let root = try fixture()
        let file = root.appendingPathComponent("材料.md")
        try Data("report".utf8).write(to: file)
        let files = try ChatAttachment.adding([file], to: [])
        let spec = TerminalLaunchSpec(executable: "/bin/cat", arguments: [], workspace: root.path, environment: [])
        let session = TerminalSession(client: .codex, profile: nil, model: "test", workspace: root.path,
                                      sessionMode: .resume, gateway: "", launchSpec: spec)
        let view = FileDropTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 400), options: TerminalOptions())
        session.control.attach(view)
        view.startProcess(executable: spec.executable, args: [], environment: ["TERM=xterm-256color"])
        defer { session.stop() }
        let row = try XCTUnwrap(TranscriptRequest(session))
        let chat = session.conversation
        let thread = UUID().uuidString.lowercased()
        chat.observe(.init(id: thread, snapshot: .init(phase: .working)))
        chat.attachments = files
        XCTAssertTrue(chat.canSend)
        await chat.submit(to: row, thread: thread) { _ in throw CancellationError() }
        XCTAssertEqual(chat.attachments, files)
        await chat.submit(to: row, thread: thread) { request in
            XCTAssertEqual(request.attachments, files)
            XCTAssertTrue(request.summary.contains(file.lastPathComponent))
            XCTAssertNil(request.queue_fingerprint)
            return .init(thread_id: thread, input_id: request.input_id, queue_fingerprint: "normalized")
        }
        XCTAssertTrue(chat.attachments.isEmpty)
        chat.observe(.init(id: thread, snapshot: .init(phase: .interrupted, interruptedTurnID: "stopped")))
        let paused = try XCTUnwrap(chat.pausedInput)
        chat.draft = "后续草稿"
        chat.attachments = files
        await chat.submit(to: row, thread: thread, resume: paused) { request in
            XCTAssertEqual(request.attachments, files)
            XCTAssertEqual(request.input_id, paused.id)
            XCTAssertEqual(request.queue_fingerprint, "normalized")
            return .init(thread_id: thread, input_id: request.input_id)
        }
        XCTAssertEqual(chat.attachments, files)
        XCTAssertEqual(chat.draft, "后续草稿")
        chat.observe(.init(id: UUID().uuidString, snapshot: .init()))
        XCTAssertTrue(chat.attachments.isEmpty)
        XCTAssertTrue(chat.draft.isEmpty)
    }
}
