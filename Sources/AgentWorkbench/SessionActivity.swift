import Foundation
import SwiftTerm

struct TranscriptRequest: Encodable {
    let instance: String
    let pid: Int32
    let profile: String
    let global: Bool
    let workspace: String
    let source: String?
    let fork: String?

    @MainActor init?(_ session: TerminalSession) {
        guard session.isRunning, session.client == .codex, session.chat == nil,
              let pid = session.control.existingView?.process.shellPid, pid > 1 else { return nil }
        instance = session.id.uuidString
        self.pid = pid
        profile = session.profileID
        global = session.isGlobal
        workspace = session.workspace
        source = session.sourceHistoryRef
        fork = session.forkSourceRef
    }
}

struct TranscriptTarget: Decodable, Equatable, Sendable {
    let path: String
    let id: String
}

struct VerifiedTranscript: Equatable, Sendable {
    let id: String
    let snapshot: ConversationSnapshot
}

actor TranscriptMonitor {
    private var readers: [String: CodexTranscriptReader] = [:]

    func read(_ targets: [String: TranscriptTarget]) -> [String: VerifiedTranscript] {
        var result: [String: VerifiedTranscript] = [:]
        var next: [String: CodexTranscriptReader] = [:]
        for (key, target) in targets {
            var reader = readers.removeValue(forKey: key) ?? CodexTranscriptReader()
            guard let snapshot = try? reader.read(url: URL(fileURLWithPath: target.path), sessionID: target.id) else { continue }
            result[key] = VerifiedTranscript(id: target.id, snapshot: snapshot)
            next[key] = reader
        }
        readers = next
        return result
    }
}

struct SessionActivity: Equatable {
    private(set) var transcript: VerifiedTranscript?
    private var chatPhase: ConversationPhase?
    private var completedInput = ""
    var remote = false
    var unread = false
    var output: Date?
    var lastActivity: Date? { transcript?.snapshot.lastActivity ?? output }
    var phase: ConversationPhase { chatPhase ?? transcript?.snapshot.phase ?? .unknown }
    var needsAttention: Bool { unread || phase == .awaitingApproval || phase == .awaitingReply }

    mutating func update(_ current: VerifiedTranscript?, openedAt: Date, viewed: Bool) {
        let previous = transcript
        transcript = current
        if previous?.id != current?.id { unread = false }
        if viewed { unread = false; return }
        guard let current, let reply = current.snapshot.messages.last(where: { $0.role == .assistant }) else { return }
        if previous?.id == current.id {
            if previous?.snapshot.messages.last(where: { $0.role == .assistant })?.id != reply.id { unread = true }
        } else if current.snapshot.messages.last?.id == reply.id,
                  (reply.timestamp ?? .distantPast) >= openedAt {
            unread = true
        }
    }

    @MainActor mutating func update(_ chat: ChatSession, viewed: Bool) {
        let state = chat.snapshot
        chatPhase = state.activityPhase
        if chatPhase == .completed && completedInput != state.last_input_id {
            completedInput = state.last_input_id
            unread = true
        }
        if viewed { unread = false }
        remote = chat.lease.hasRemoteControl
        output = chat.lastUpdate
    }

    func label(running: Bool) -> String {
        guard running else { return chatPhase == nil ? "终端已退出" : "对话已结束" }
        switch phase {
        case .unknown: return chatPhase == nil ? "终端已打开" : "图形对话"
        case .working: return "处理中"
        case .awaitingApproval: return "待审批"
        case .awaitingReply: return "等你回复"
        case .completed: return "本轮结束"
        case .failed: return "本轮失败"
        case .interrupted: return "已中断"
        }
    }
}
