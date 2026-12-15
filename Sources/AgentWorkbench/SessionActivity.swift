import Darwin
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
    var checkInteraction: Bool?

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
    var live: Bool?
    var interaction: ConversationPhase?
}

struct VerifiedTranscript: Equatable, Sendable {
    let id: String
    var snapshot: ConversationSnapshot
}

struct TranscriptWatch: Equatable, Sendable {
    let instance: UUID
    let pid: Int32
    let target: TranscriptTarget
}

actor TranscriptMonitor {
    private struct Entry {
        let target: TranscriptTarget
        var reader = CodexTranscriptReader()
    }
    private var readers: [String: Entry] = [:]

    private func readOne(key: String, target: TranscriptTarget) -> VerifiedTranscript? {
        var entry = readers.removeValue(forKey: key) ?? Entry(target: target)
        if entry.target != target { entry = Entry(target: target) }
        guard let snapshot = try? entry.reader.read(url: URL(fileURLWithPath: target.path), sessionID: target.id) else { return nil }
        readers[key] = entry
        return VerifiedTranscript(id: target.id, snapshot: snapshot)
    }

    func read(_ targets: [String: TranscriptTarget]) -> [String: VerifiedTranscript] {
        var result: [String: VerifiedTranscript] = [:]
        readers = readers.filter { targets[$0.key] == $0.value.target }
        for (key, target) in targets {
            result[key] = readOne(key: key, target: target)
        }
        return result
    }

    /// Follow just the visible, verified rollout. Full process/ownership checks
    /// run independently and revoke this reader when the target changes.
    func follow(_ watch: TranscriptWatch,
                deliver: @MainActor @Sendable (VerifiedTranscript?) -> Void) async {
        let key = watch.instance.uuidString
        guard readers[key]?.target == watch.target, !Task.isCancelled else { return }
        let fd = open(watch.target.path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return } // The normal activity scan is also the fallback.
        var watchedFile = stat()
        guard fstat(fd, &watchedFile) == 0, watchedFile.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .revoke],
            queue: .global(qos: .userInitiated))
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        source.setCancelHandler { close(fd) }
        source.setEventHandler { continuation.yield(()) }
        source.setRegistrationHandler { continuation.yield(()) } // Catch up after switching tabs.
        source.activate()
        defer { source.cancel() }
        for await _ in changes {
            guard !Task.isCancelled, readers[key]?.target == watch.target else { return }
            // A vnode watch stays on the old file after a rename. Let the next
            // ownership scan rebind even if the replacement has the same name.
            var current = stat()
            guard lstat(watch.target.path, &current) == 0, watchedFile.st_dev == current.st_dev,
                  watchedFile.st_ino == current.st_ino else {
                readers[key] = nil
                await deliver(nil)
                return
            }
            let value = readOne(key: key, target: watch.target)
            await deliver(value)
            guard value != nil else { return }
            // Coalesce bursts from tool-heavy turns without polling while idle.
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
        }
    }
}

struct SessionActivity: Equatable {
    private(set) var transcript: VerifiedTranscript?
    var watch: TranscriptWatch?
    private var chatPhase: ConversationPhase?
    private var completedInput = ""
    var remote = false
    var unread = false
    var output: Date?
    var lastActivity: Date? { transcript?.snapshot.lastActivity ?? output }
    var phase: ConversationPhase {
        if let chatPhase { return chatPhase }
        if let watch, watch.target.id == transcript?.id,
           let hint = watch.target.interaction, hint == .awaitingApproval || hint == .awaitingReply {
            return hint
        }
        return transcript?.snapshot.phase ?? .unknown
    }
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
