import Darwin
import Foundation

enum ConversationPhase: String, Sendable, Decodable {
    case unknown, working, awaitingApproval, awaitingReply, completed, failed, interrupted
}

struct ConversationMessage: Identifiable, Equatable, Sendable {
    enum Role: String, Sendable { case user, assistant }
    let id: String
    let role: Role
    let text: String
    let timestamp: Date?
}

struct ConversationSnapshot: Equatable, Sendable {
    var messages: [ConversationMessage] = []
    var phase: ConversationPhase = .unknown {
        didSet {
            if phase != .working { activeTurnID = nil }
            if phase != .interrupted { interruptedTurnID = nil }
        }
    }
    var activeTurnID: String?
    var interruptedTurnID: String?
    var lastActivity: Date?
    // Acknowledgements are local-only. Capture them even if the matching
    // response_item already provided the visible text for this message.
    var receivedInputs: [String] = []
}

/// One reader per tab. The caller supplies the verified rollout path, never a project directory.
struct CodexTranscriptReader: Sendable {
    private typealias Record = [String: Any]
    // Codex logs an image twice (response_item and item_completed). A 20 MiB
    // selection can therefore append over 53 MiB before the next poll.
    private static let maxImageRecord = 32 * 1024 * 1024
    private static let tailLimit = 2 * maxImageRecord
    private static let maxLine = 2 * 1024 * 1024
    private static let maxMessages = 200
    private static let maxText = 16_384

    private var session = ""
    private var inode: ino_t = 0
    private var device: dev_t = 0
    private var offset: UInt64 = 0
    private var headerPrefix = Data()
    private var suffix = Data()
    private var snapshot = ConversationSnapshot()
    private var lastSource: String?
    private var activeTurn: String?

    mutating func read(url: URL, sessionID: String) throws -> ConversationSnapshot {
        guard url.isFileURL, !sessionID.isEmpty else { throw CocoaError(.fileReadInvalidFileName) }
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let size = UInt64(info.st_size)
        if session != sessionID || inode != info.st_ino || device != info.st_dev || size < offset {
            self = Self()
        }
        // Detect truncation followed by a rewrite between two polls, including same-size rewrites.
        if offset > 0, try file.read(upToCount: headerPrefix.count) != headerPrefix {
            self = Self()
        }
        if offset > 0 {
            try file.seek(toOffset: offset - UInt64(suffix.count))
            if try file.read(upToCount: suffix.count) != suffix { self = Self() }
        }
        if session.isEmpty || size - offset > Self.tailLimit {
            self = Self()
            try file.seek(toOffset: 0)
            let header = try file.read(upToCount: min(Int(size), Self.maxLine)) ?? Data()
            guard let end = header.firstIndex(of: 10), let row = Self.record(header[..<end]),
                  row["type"] as? String == "session_meta",
                  let meta = row["payload"] as? Record, meta["id"] as? String == sessionID else {
                throw CocoaError(.fileReadCorruptFile)
            }
            session = sessionID
            inode = info.st_ino
            device = info.st_dev
            offset = UInt64(end + 1)
            headerPrefix = Data(header.prefix(min(end + 1, 4096)))
            suffix = Data(header[..<(end + 1)].suffix(128))
        }
        if size == offset { return snapshot }
        // A cold read of a huge rollout only needs its recent complete lines.
        let count = min(Int(size - offset), Self.tailLimit + 1)
        let start = size - UInt64(count)
        try file.seek(toOffset: start)
        let data = try file.read(upToCount: count) ?? Data()
        var cursor = data.startIndex
        if start > offset {
            guard let end = data.firstIndex(of: 10) else { return snapshot }
            cursor = end + 1
        }
        while let end = data[cursor...].firstIndex(of: 10) {
            let line = data[cursor..<end]
            if line.count <= Self.maxLine || Self.mayHaveImageReceipt(line), let row = Self.record(line) {
                do {
                    try consume(row, position: start + UInt64(cursor))
                } catch {
                    self = Self()
                    throw error
                }
            }
            cursor = end + 1
        }
        // Leave a partial UTF-8/JSON record for the next poll.
        if cursor > 0 {
            offset = start + UInt64(cursor)
            suffix = Data(data[..<cursor].suffix(128))
        }
        return snapshot
    }

    private static func record(_ data: Data) -> Record? {
        (try? JSONSerialization.jsonObject(with: data)) as? Record
    }

    private static func mayHaveImageReceipt(_ data: Data) -> Bool {
        // Skip oversized tool results and the duplicate response_item. Only
        // event_msg carries the client ID that removes this input from the queue.
        guard data.count <= maxImageRecord else { return false }
        let marker = Data("\"event_msg\"".utf8)
        return data.prefix(256).range(of: marker) != nil || data.suffix(256).range(of: marker) != nil
    }

    private mutating func consume(_ row: Record, position: UInt64) throws {
        guard let kind = row["type"] as? String, let payload = row["payload"] as? Record else { return }
        if kind == "session_meta" {
            guard payload["id"] as? String == session else { throw CocoaError(.fileReadCorruptFile) }
            return
        }
        let type = payload["type"] as? String
        if kind == "event_msg" {
            let turn = payload["turn_id"] as? String
            if type == "task_started" || type == "turn_started" {
                activeTurn = turn
                lastSource = nil
                snapshot.phase = .working
                snapshot.activeTurnID = turn
            } else {
                if let turn, let activeTurn, turn != activeTurn { return }
                switch type {
                case "task_complete", "turn_complete":
                    snapshot.phase = payload["error"] is Record ? .failed : .completed
                    lastSource = nil
                case "turn_aborted":
                    snapshot.phase = .interrupted
                    // Older CLIs omit the turn ID. Bind the action to this
                    // exact stop record so a later interruption cannot reuse it.
                    snapshot.interruptedTurnID = turn.flatMap { $0.isEmpty ? nil : $0 } ?? "offset-\(position)"
                case "turn_failed": snapshot.phase = .failed
                case "thread_rolled_back":
                    if let count = payload["num_turns"] as? Int, count > 0 {
                        rollback(count)
                    }
                case "item_completed":
                    if let item = payload["item"] as? Record,
                       let name = item["type"] as? String, ["UserMessage", "userMessage", "user_message"].contains(name),
                       let id = (item["client_id"] ?? item["clientId"]) as? String, UUID(uuidString: id) != nil {
                        snapshot.receivedInputs.append(id.lowercased())
                        if snapshot.receivedInputs.count > Self.maxMessages { snapshot.receivedInputs.removeFirst() }
                    }
                case "user_message", "agent_message": break
                default: return
                }
            }
        } else if kind != "response_item" { return }

        let date = (row["timestamp"] as? String).flatMap { timestamp in
            try? Date(timestamp, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: timestamp.contains(".")))
        }
        if let date { snapshot.lastActivity = date }
        guard let (role, text) = Self.message(kind: kind, payload: payload) else { return }
        // Rollouts may record a public message as both an event and an API response item.
        // Keep legitimate repeats from the same stream, including repeated user prompts.
        if let lastSource, lastSource != kind, let last = snapshot.messages.last,
           last.role == role, last.text == text {
            self.lastSource = nil
            return
        }
        lastSource = kind
        snapshot.messages.append(ConversationMessage(id: "\(session):\(position)", role: role, text: text, timestamp: date))
        if snapshot.messages.count > Self.maxMessages { snapshot.messages.removeFirst() }
    }

    private mutating func rollback(_ count: Int) {
        let indices = snapshot.messages.indices.filter { snapshot.messages[$0].role == .user }
        let start = indices.count >= count ? indices[indices.count - count] : 0
        snapshot.messages.removeSubrange(start...)
        snapshot.phase = .unknown
        activeTurn = nil
        lastSource = nil
    }

    private static func message(kind: String, payload: Record) -> (ConversationMessage.Role, String)? {
        let item: Record
        let role: ConversationMessage.Role
        if kind == "response_item" {
            guard payload["type"] == nil || payload["type"] as? String == "message" else { return nil }
            item = payload["message"] as? Record ?? payload
            guard let label = item["role"] as? String, let sender = ConversationMessage.Role(rawValue: label) else { return nil }
            role = sender
        } else {
            item = payload["item"] as? Record ?? payload
            switch item["type"] as? String {
            case "user_message", "UserMessage", "userMessage": role = .user
            case "agent_message", "AgentMessage", "agentMessage": role = .assistant
            default: return nil
            }
        }
        guard isVisible(item), isVisible(payload) else { return nil }
        let content = item["content"] ?? item["message"]
        var text = content as? String ?? ""
        if let parts = content as? [Record] {
            text = parts.compactMap { part -> String? in
                guard let type = part["type"] as? String, ["input_text", "output_text", "text", "Text"].contains(type),
                      isVisible(part) else { return nil }
                return part["text"] as? String
            }.joined(separator: "\n")
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if role == .user {
            let wrappers = ["# AGENTS.md instructions", "<environment_context>", "<INSTRUCTIONS>", "<system-reminder>",
                            "<skills_instructions>", "<turn_aborted>", "<subagent_notification>", "<permissions instructions>"]
            if wrappers.contains(where: { text.hasPrefix($0) }) { return nil }
        }
        if text.utf8.count > maxText {
            var end = text.utf8.index(text.startIndex, offsetBy: maxText)
            while !text.unicodeScalars.indices.contains(end) { end = text.utf8.index(before: end) }
            text = String(text[..<end]) + "…"
        }
        return (role, text)
    }

    private static func isVisible(_ item: Record) -> Bool {
        item["hidden"] as? Bool != true && item["is_hidden"] as? Bool != true
            && item["visibility"] as? String != "hidden" && item["channel"] as? String != "analysis"
            && item["recipient"] as? String ?? "all" == "all"
    }
}
