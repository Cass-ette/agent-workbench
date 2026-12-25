import Darwin
import Foundation
import Combine

/// Wire format for a single interactive harness. No TUI scraping or terminal input.
struct ChatSnapshot: Codable, Equatable, Sendable {
    struct Message: Codable, Equatable, Sendable {
        enum Role: String, Codable, Sendable { case user, assistant }
        let role: Role
        let text: String
    }
    struct Approval: Codable, Equatable, Sendable {
        let id: String
        let command: String
        let reason: String
    }
    enum Phase: String, Codable, Sendable {
        case starting, idle, working, approval, failed, interrupted
    }
    var messages: [Message] = []
    var phase: Phase = .starting
    var turn_id = ""
    var error = ""
    var activities: [String] = []
    var diff = ""
    var approval: Approval?
    var model = ""
    var revision = ""
    var thread_id = ""
    var last_input_id = ""
    var rejected_input_id: String?
    var finished_turn_id: String?
    var closed = false

    var busy: Bool { phase == .working || phase == .approval }
    var canSend: Bool { !closed && !busy && phase != .starting && !thread_id.isEmpty && turn_id.isEmpty && approval == nil }
    var canStop: Bool { !closed && busy && !turn_id.isEmpty }
    var activityPhase: ConversationPhase {
        switch phase {
        case .starting: .unknown
        case .idle: messages.isEmpty ? .unknown : .completed
        case .working: .working
        case .approval: .awaitingApproval
        case .failed: .failed
        case .interrupted: .interrupted
        }
    }
}

enum ChatAction: Equatable, Sendable {
    static let textLimit = 16_384
    case send(id: String, text: String, attachments: [ChatAttachment] = [])
    case stop(turn: String)
    case decision(request: String, allow: Bool)

    // Only these fields may cross the SSH -> harness boundary.
    static func parse(_ request: [String: Any], resolved: [ChatAttachment] = []) throws -> Self {
        switch request["action"] as? String {
        case "send":
            if let id = request["input_id"] as? String, let text = request["text"] as? String {
                return .send(id: id, text: text, attachments: resolved)
            }
        case "stop":
            if let turn = request["turn_id"] as? String { return .stop(turn: turn) }
        case "decision":
            if let id = request["request_id"] as? String, let value = request["allow"] as? NSNumber,
               CFGetTypeID(value) == CFBooleanGetTypeID() {
                return .decision(request: id, allow: value.boolValue)
            }
        default: break
        }
        throw RemoteWorkbenchError.invalid("图形对话操作无效，请刷新后重试。")
    }

    func line(for snapshot: ChatSnapshot) throws -> Data {
        guard !snapshot.closed else { throw RemoteWorkbenchError.invalid("对话已结束。") }
        var payload: [String: Any]
        switch self {
        case .send(let id, let text, let attachments):
            guard snapshot.canSend, UUID(uuidString: id) != nil, id != snapshot.last_input_id,
                  text.utf8.count <= Self.textLimit, !text.contains("\0"), (!attachments.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) else {
                throw RemoteWorkbenchError.invalid("当前无法发送，请检查会话状态和消息长度。")
            }
            try ChatAttachment.validate(attachments)
            payload = ["action": "send", "input_id": id, "text": text]
            if !attachments.isEmpty {
                payload["attachments"] = attachments.map { ["kind": $0.kind.rawValue, "path": $0.path] }
            }
        case .stop(let turn):
            guard snapshot.canStop && turn == snapshot.turn_id else {
                throw RemoteWorkbenchError.invalid("该轮对话已结束或已切换。")
            }
            payload = ["action": "stop", "turn_id": turn]
        case .decision(let id, let allow):
            guard snapshot.phase == .approval, !id.isEmpty, id == snapshot.approval?.id else {
                throw RemoteWorkbenchError.invalid("该审批已处理或已失效。")
            }
            payload = ["action": "decision", "request_id": id, "allow": allow]
        }
        var data = try JSONSerialization.data(withJSONObject: payload)
        data.append(10)
        return data
    }

    func acknowledged(by state: ChatSnapshot) -> Bool {
        if state.closed || state.phase == .failed { return true }
        switch self {
        case .send(let id, _, _): return state.last_input_id == id || state.rejected_input_id == id
        case .stop(let turn): return !state.busy || state.turn_id != turn
        case .decision(let id, _): return state.approval?.id != id
        }
    }
}

struct QueuedChatMessage: Identifiable, Equatable {
    let id: String
    let text: String
    let attachments: [ChatAttachment]
}

extension TerminalLaunchSpec {
    /// Run the same profile launcher directly. A login shell or a PTY could corrupt the JSON stream.
    func chatProcess() -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = (arguments.first == "-I" ? arguments : ["-I"] + arguments) + ["--chat"]
        process.currentDirectoryURL = URL(fileURLWithPath: workspace, isDirectory: true)
        var env = [String: String]()
        for pair in environment {
            if let i = pair.firstIndex(of: "=") {
                env[String(pair[..<i])] = String(pair[pair.index(after: i)...])
            }
        }
        process.environment = env
        process.standardError = FileHandle.nullDevice
        return process
    }
}

/// The process belongs to the tab, never to a SwiftUI view that might be recreated.
@MainActor final class ChatSession: ObservableObject {
    let readingPosition = ChatReadingPosition()
    @Published private(set) var snapshot = ChatSnapshot()
    @Published private(set) var pending: ChatAction?
    @Published private(set) var queued: [QueuedChatMessage] = []
    @Published private(set) var localError = ""
    @Published var draft = ""
    @Published var attachments: [ChatAttachment] = []
    private(set) var lastUpdate = Date()
    private var process: Process?
    private var writer: FileHandle?
    private let writes = DispatchQueue(label: "workbench.chat.input")
    private var pendingLocal = false
    private var queuedInputID: String?
    @Published private(set) var queuePaused = false
    let lease: RemoteTerminalBuffer

    init(lease: RemoteTerminalBuffer) { self.lease = lease }

    func start(process: Process, onExit: @escaping @MainActor (Int32) -> Void) throws {
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // A helper exiting as the user submits a message must not terminate the desktop.
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw RemoteWorkbenchError.invalid("无法准备图形对话输入。")
        }
        try process.run()
        self.process = process
        writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try Self.readSnapshots(reader) { state in
                    DispatchQueue.main.async { [weak self] in self?.receive(state) }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.localError = "无法读取图形对话，请检查客户端版本。"
                    self?.close()
                }
            }
            try? reader.close()
            process.waitUntilExit()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if !self.snapshot.closed && self.snapshot.error.isEmpty && self.localError.isEmpty {
                    self.localError = "图形对话意外退出，请检查登录状态、调用配置和客户端版本。"
                }
                self.close()
                self.process = nil
                onExit(process.terminationStatus)
            }
        }
    }

    // Decode complete UTF-8 records off the main thread. Bound an unterminated record.
    nonisolated private static func readSnapshots(_ reader: FileHandle, consume: (ChatSnapshot) -> Void) throws {
        let decoder = JSONDecoder()
        var line = Data()
        var bytes = [UInt8](repeating: 0, count: 65_536)
        while true {
            // FileHandle.read(upToCount:) can wait for a full buffer on Darwin.
            // read(2) yields as soon as a single update is available.
            let count = bytes.withUnsafeMutableBytes { Darwin.read(reader.fileDescriptor, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw CocoaError(.fileReadUnknown)
            }
            let chunk = Data(bytes.prefix(count))
            var start = chunk.startIndex
            while let end = chunk[start...].firstIndex(of: 10) {
                line.append(chunk[start..<end])
                if !line.isEmpty { consume(try decoder.decode(ChatSnapshot.self, from: line)) }
                line.removeAll(keepingCapacity: true)
                start = end + 1
            }
            line.append(chunk[start...])
            if line.count > 8 * 1024 * 1024 { throw CocoaError(.fileReadTooLarge) }
        }
        if !line.isEmpty { throw CocoaError(.fileReadCorruptFile) }
    }

    private func receive(_ next: ChatSnapshot) {
        guard !snapshot.closed else { return }
        let newError = !next.error.isEmpty && next.error != snapshot.error
        if let pending, pending.acknowledged(by: next) || newError {
            if case let .send(id, text, files) = pending {
                if queuedInputID == id {
                    queuedInputID = nil
                    if next.last_input_id == id { queued.removeAll { $0.id == id } }
                    else { queuePaused = true }
                } else if pendingLocal && next.last_input_id == id {
                    if draft == text { draft = "" }
                    attachments.removeAll { files.contains($0) }
                }
            }
            self.pending = nil
        }
        if !queued.isEmpty && (next.phase == .failed || newError || lease.hasRemoteControl) { queuePaused = true }
        lastUpdate = Date()
        if snapshot.thread_id != next.thread_id { readingPosition.top = nil }
        snapshot = next
        drainQueue()
    }

    var canSendDraft: Bool {
        snapshot.canSend && pending == nil && queued.isEmpty && !queuePaused &&
            draft.utf8.count <= ChatAction.textLimit && !draft.contains("\0") &&
            (!attachments.isEmpty || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var canQueueDraft: Bool {
        !snapshot.closed && !queuePaused && !lease.hasRemoteControl && pending == nil && queued.count < 10 &&
            draft.utf8.count <= ChatAction.textLimit && !draft.contains("\0") &&
            (!attachments.isEmpty || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) &&
            snapshot.phase == .working && snapshot.approval == nil
    }

    func enqueueDraft(interrupt: Bool = false) {
        guard canQueueDraft, !interrupt || snapshot.canStop else { return }
        let item = QueuedChatMessage(id: UUID().uuidString, text: draft, attachments: attachments)
        do { try ChatAttachment.validate(item.attachments) }
        catch { localError = error.localizedDescription; return }
        if interrupt {
            do { try submit(.stop(turn: snapshot.turn_id), client: nil) }
            catch { localError = error.localizedDescription; return }
            queued.insert(item, at: 0)
        } else { queued.append(item) }
        draft = ""
        attachments = []
        localError = ""
    }

    func removeQueued(_ id: String) {
        guard queuedInputID != id else { return }
        queued.removeAll { $0.id == id }
        if queued.isEmpty { queuePaused = false }
        drainQueue()
    }

    func retryQueue() {
        guard pending == nil, !lease.hasRemoteControl else { return }
        queuePaused = false
        drainQueue()
    }

    private func drainQueue() {
        guard !queuePaused, !lease.hasRemoteControl, queuedInputID == nil, pending == nil, snapshot.canSend,
              let item = queued.first else { return }
        let action = ChatAction.send(id: item.id, text: item.text, attachments: item.attachments)
        queuedInputID = item.id
        do { try submit(action, client: nil) }
        catch {
            queuedInputID = nil
            queuePaused = true
            localError = error.localizedDescription
        }
    }

    var terminalBlocker: String? {
        if snapshot.closed { return "图形对话已结束，可从历史记录恢复。" }
        if lease.hasRemoteControl { return "请先收回移动端的输入控制。" }
        if pending != nil || !snapshot.canSend { return "请先完成当前操作或停止本轮。" }
        if !queued.isEmpty { return "请先处理排队消息。" }
        if !draft.isEmpty || !attachments.isEmpty { return "请先发送或清空草稿和附件。" }
        if snapshot.finished_turn_id?.isEmpty != false { return "请先完成一轮对话，保存会话记录。" }
        return nil
    }

    func perform(_ action: ChatAction) {
        if case .stop = action, !queued.isEmpty { queuePaused = true }
        do { try submit(action, client: nil) }
        catch { localError = error.localizedDescription }
    }

    func reclaim() {
        objectWillChange.send()
        lease.release()
    }

    private func submit(_ action: ChatAction, client: String?) throws {
        guard pending == nil, let writer, process?.isRunning == true else {
            throw RemoteWorkbenchError.invalid("会话已退出或上一项操作尚未确认，请刷新对话。")
        }
        let data = try action.line(for: snapshot)
        if let client {
            var inputID: String?
            if case .send(let id, _, _) = action { inputID = id }
            guard try lease.requireControl(client, inputID: inputID) else {
                throw RemoteWorkbenchError.invalid("此消息已经提交，请刷新对话。")
            }
        } else {
            lease.release()
        }
        pendingLocal = client == nil && queuedInputID == nil
        if case .stop = action, !queued.isEmpty, client != nil { queuePaused = true }
        pending = action
        localError = ""
        writes.async { [weak self] in
            do { try writer.write(contentsOf: data) }
            catch {
                DispatchQueue.main.async { [weak self] in
                    self?.localError = "与客户端的连接已断开，请确认最后一条消息是否送达。"
                    self?.close()
                }
            }
        }
    }

    func remote(_ request: [String: Any], sessionID: String, client: String, uploads: RemoteAttachments? = nil) async throws -> [String: Any] {
        guard !client.isEmpty else { throw RemoteWorkbenchError.invalid("控制端标识无效。") }
        switch request["action"] as? String {
        case "state": break
        case "release":
            objectWillChange.send()
            lease.release(client)
        case "claim":
            guard !snapshot.closed else { throw RemoteWorkbenchError.invalid("对话已结束。") }
            objectWillChange.send()
            if !queued.isEmpty { queuePaused = true }
            lease.claim(client)
        default:
            guard lease.controlsInput(client) else {
                throw RemoteWorkbenchError.invalid("请先接管会话输入。")
            }
            let files = try RemoteAttachments.resolve(request, store: uploads, session: sessionID, owner: client)
            let action = try ChatAction.parse(request, resolved: files)
            try submit(action, client: client)
            // Usually the acknowledgement follows in milliseconds. Never resend on timeout.
            for _ in 0..<50 where pending == action {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        var value = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any] ?? [:]
        value["session_id"] = sessionID
        let viewing = request["action"] as? String == "state" && request["read_only"] as? Bool == true
        value["can_write"] = !snapshot.closed && !viewing && lease.snapshot(after: 0, client: client)["can_write"] as? Bool == true
        return value
    }

    func close() {
        lease.release()
        pending = nil
        snapshot.closed = true
        if let writer {
            self.writer = nil
            writes.async { try? writer.close() }
            if let process {
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                    if process.isRunning { process.terminate() }
                }
            }
        }
    }
}
