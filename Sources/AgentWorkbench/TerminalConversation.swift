import SwiftUI

/// Only queue verified inputs on an already verified Codex thread. This never owns a second
/// session and never writes to the (possibly hidden) terminal's input buffer.
@MainActor
final class TerminalConversation: ObservableObject {
    let readingPosition = ChatReadingPosition()
    struct Submission: Encodable {
        let terminal: TranscriptRequest
        let thread_id: String
        let input_id: String
        let text: String
        let interrupted_turn_id: String?
        var steer_turn_id: String?
        var require_live: Bool?
        var attachments: [ChatAttachment]?
        var queue_fingerprint: String?
        var summary: String {
            let names = (attachments ?? []).map(\.label)
            return (names + [text]).filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    struct Receipt: Decodable {
        struct Head: Decodable {
            let input_id: String
            let text: String
            var attachments: [ChatAttachment]?
        }

        let thread_id: String
        let input_id: String
        var steered: Bool?
        var queue_notice: String?
        var paused_head: Head?
        var queue_fingerprint: String?
    }

    struct PausedInput: Equatable {
        let id: String
        let turn: String
    }

    @Published var draft = ""
    @Published var attachments: [ChatAttachment] = []
    @Published private(set) var pending = false
    @Published private(set) var queued: [Submission] = []
    @Published private(set) var error = ""
    @Published private(set) var queueNotice: String?
    @Published private(set) var interruptedTurnID: String?
    @Published private(set) var starting: PausedInput?
    private(set) var threadID: String?
    private var received: [String] = []
    private var attempt: String?

    var pausedInput: PausedInput? {
        guard let interruptedTurnID, let first = queued.first else { return nil }
        return PausedInput(id: first.input_id, turn: interruptedTurnID)
    }

    var acceptsInput: Bool {
        threadID != nil && !pending && pausedInput == nil && queued.count < 32
    }

    private static func valid(_ text: String, _ attachments: [ChatAttachment]) -> Bool {
        !text.contains("\0") && text.utf8.count <= ChatAction.textLimit
            && (!attachments.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var canSend: Bool { acceptsInput && Self.valid(draft, attachments) }

    func observe(_ transcript: VerifiedTranscript) {
        if threadID != transcript.id {
            // /new or /resume in the same PTY changes the conversation.
            readingPosition.top = nil
            threadID = transcript.id
            attempt = nil
            pending = false
            draft = ""
            attachments = []
            error = ""
            queueNotice = nil
            starting = nil
            queued = []
        }
        let snapshot = transcript.snapshot
        let turn = snapshot.phase == .interrupted ? (snapshot.interruptedTurnID ?? "unknown") : nil
        if interruptedTurnID != turn {
            interruptedTurnID = turn
            starting = nil
        }
        received = transcript.snapshot.receivedInputs
        if queued.contains(where: { received.contains($0.input_id) }) {
            if let first = queued.first, received.contains(first.input_id) {
                queueNotice = nil
                starting = nil
            }
            queued.removeAll { received.contains($0.input_id) }
        }
    }

    func submit(to terminal: TranscriptRequest, thread: String, resume: PausedInput? = nil, steer: String? = nil,
                using send: (Submission) async throws -> Receipt) async {
        guard !pending, thread == threadID else { return }
        let request: Submission
        if let resume {
            // A stale button must never start a different input or a later interruption.
            guard resume == pausedInput, starting == nil, let first = queued.first,
                  first.terminal.instance == terminal.instance, first.terminal.pid == terminal.pid else { return }
            request = Submission(terminal: terminal, thread_id: thread, input_id: first.input_id,
                                 text: first.text, interrupted_turn_id: resume.turn, attachments: first.attachments,
                                 queue_fingerprint: first.queue_fingerprint)
        } else {
            guard canSend else { return }
            request = Submission(terminal: terminal, thread_id: thread, input_id: UUID().uuidString.lowercased(),
                                 text: draft, interrupted_turn_id: interruptedTurnID,
                                 steer_turn_id: steer, attachments: attachments.isEmpty ? nil : attachments)
        }
        error = ""
        do {
            let reply = try await dispatch(request, resuming: resume != nil, using: send)
            if reply.paused_head == nil && resume == nil {
                if draft == request.text { draft = "" }
                attachments.removeAll { request.attachments?.contains($0) == true }
            }
        } catch {
            if threadID == thread && !received.contains(request.input_id) {
                if resume != nil { queueNotice = error.localizedDescription }
                else { self.error = error.localizedDescription }
            }
        }
    }

    /// Remote messages share the queue and receipts, never the desktop draft.
    func submitRemote(to terminal: TranscriptRequest, thread: String, id: String, text: String,
                      attachments: [ChatAttachment] = [],
                      using send: (Submission) async throws -> Receipt) async throws -> Receipt {
        guard acceptsInput, thread == threadID, UUID(uuidString: id) != nil, Self.valid(text, attachments),
              !received.contains(id), !queued.contains(where: { $0.input_id == id }) else {
            throw RemoteWorkbenchError.invalid("消息重复、内容无效或队列暂不可用，请先核对对话。")
        }
        let request = Submission(terminal: terminal, thread_id: thread, input_id: id, text: text,
                                 interrupted_turn_id: interruptedTurnID, require_live: true,
                                 attachments: attachments.isEmpty ? nil : attachments)
        return try await dispatch(request, resuming: false, using: send)
    }

    private func dispatch(_ request: Submission, resuming: Bool,
                          using send: (Submission) async throws -> Receipt) async throws -> Receipt {
        if !resuming, let files = request.attachments { try ChatAttachment.validate(files) }
        let id = request.input_id
        attempt = id
        pending = true
        defer {
            if attempt == id {
                pending = false
                attempt = nil
            }
        }
        let reply: Receipt
        do {
            reply = try await send(request)
        } catch {
            // The verified rollout may acknowledge this exact input before the
            // queue connection closes without a response. Never offer it again.
            guard attempt == id, threadID == request.thread_id, received.contains(id) else { throw error }
            return Receipt(thread_id: request.thread_id, input_id: id)
        }
        guard attempt == id, reply.thread_id == request.thread_id, reply.input_id == id else {
            throw RemoteWorkbenchError.invalid("未确认发送结果，请先到终端核对。")
        }
        // After reopening a tab the server can know about an older item
        // before this view does. The current draft was never enqueued.
        if request.steer_turn_id != nil {
            guard reply.steered == true else { throw RemoteWorkbenchError.invalid("原会话未确认补充指令，请核对后再试。") }
            return reply
        }
        if let head = reply.paused_head {
            if !received.contains(head.input_id) {
                queued.removeAll { $0.input_id == head.input_id }
                queued.insert(Submission(terminal: request.terminal, thread_id: request.thread_id,
                                         input_id: head.input_id, text: head.text,
                                         interrupted_turn_id: interruptedTurnID, attachments: head.attachments), at: 0)
                queueNotice = reply.queue_notice
            }
        } else if !received.contains(id) {
            if !resuming {
                var entry = request
                entry.queue_fingerprint = reply.queue_fingerprint
                queued.append(entry)
            }
            if queued.first?.input_id == id {
                queueNotice = reply.queue_notice
                if reply.queue_notice == nil, let pausedInput, request.interrupted_turn_id == pausedInput.turn {
                    starting = pausedInput
                }
            }
        }
        return reply
    }
}

struct TerminalConversationPane: View {
    @ObservedObject var model: ManagerModel
    @ObservedObject var session: TerminalSession
    @ObservedObject var conversation: TerminalConversation
    @Environment(\.workbenchPalette) private var palette
    private var activity: SessionActivity { model.activity(session) }
    private var interacting: Bool { model.interactiveTabs.contains(session.id) }

    private func showTerminal() { model.showConversation(false, for: session) }

    var body: some View {
        VStack(spacing: 0) {
            if let transcript = activity.transcript {
                if transcript.snapshot.messages.isEmpty {
                    ContentUnavailableView("等待 Codex 消息", systemImage: "text.bubble")
                } else {
                    ChatTimeline(position: conversation.readingPosition, state: transcript.snapshot.chatDisplay, client: .codex, workspace: session.workspace)
                        .id(transcript.id)
                }
                if !session.isRunning {
                    Text("终端已退出").foregroundStyle(.secondary).padding()
                } else if !interacting {
                    composer(thread: transcript.id)
                }
            } else {
                ContentUnavailableView {
                    Label("尚未确认当前对话", systemImage: "text.bubble")
                } description: {
                    Text("请先在终端发送第一条消息。工作台确认原会话后就能在这里继续。")
                } actions: {
                    Button("返回终端", action: showTerminal)
                }
            }
            if interacting && session.isRunning { terminalKeys }
        }
        .onChange(of: activity.phase, initial: true) { _, phase in
            if phase == .awaitingApproval || phase == .awaitingReply {
                model.showInteraction(true, for: session)
            }
        }
        .onChange(of: session.isRunning) { _, running in
            if !running { model.showInteraction(false, for: session) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(palette.color("text"))
        .background(palette.color("base"))
    }

    private var terminalKeys: some View {
        HStack(spacing: 8) {
            Text("按原终端提示选择允许或拒绝").lineLimit(1)
            Spacer()
            if session.control.replay.hasRemoteControl {
                Button("收回控制") {
                    session.control.replay.release()
                    conversation.objectWillChange.send()
                }
            } else {
                ForEach(EmbeddedTerminalControl.InteractionKey.allCases, id: \.self) { key in
                    Button(key.title) {
                        guard model.selectedTerminal === session, interacting, session.isRunning else { return }
                        session.control.sendVisibleKey(key)
                    }
                }
            }
            Button("返回输入框") { model.showInteraction(false, for: session) }
        }
        .font(.caption).controlSize(.small).padding(.horizontal, 14).padding(.vertical, 7)
        .background(palette.color("mantle"))
    }

    private func composer(thread: String) -> some View {
        let busy = activity.phase == .working
        let turn = busy && activity.watch?.target.live == true ? activity.transcript?.snapshot.activeTurnID : nil
        let remote = session.control.replay.hasRemoteControl
        let reclaim: (() -> Void)? = remote ? {
            session.control.replay.release()
            conversation.objectWillChange.send()
        } : nil
        return VStack(alignment: .leading, spacing: 10) {
            if !conversation.error.isEmpty {
                Text(verbatim: conversation.error).textSelection(.enabled).foregroundStyle(palette.color("red"))
            }
            if !conversation.queued.isEmpty {
                let paused = conversation.pausedInput
                if let paused, conversation.starting == nil {
                    HStack {
                        Label("已中断，请先发送第一条待发消息", systemImage: "pause.circle")
                            .foregroundStyle(palette.color("muted"))
                        Spacer()
                        Button("继续发送") {
                            Task { await model.replyInTerminal(session, thread: thread, resume: paused) }
                        }
                        .disabled(remote || conversation.pending)
                        .help("从第一条待发消息继续，不会重复添加。")
                    }
                }
                if let notice = conversation.queueNotice {
                    Text(verbatim: notice).font(.callout).textSelection(.enabled)
                        .foregroundStyle(palette.color("peach"))
                }
                DisclosureGroup("\(paused == nil ? "已排队" : "待发送") · \(conversation.queued.count)") {
                    ForEach(conversation.queued, id: \.input_id) { item in
                        Text(verbatim: item.summary).lineLimit(2).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.font(.callout)
            }
            ChatComposer(draft: $conversation.draft, attachments: $conversation.attachments, client: .codex, model: session.model,
                         workspace: session.workspace,
                         status: remote ? "移动端控制中" : conversation.pending ? "正在提交" :
                             conversation.starting != nil ? "正在启动" : conversation.pausedInput != nil ? "队列已暂停" :
                             busy ? "回车排队" : "⌘ ↩ 发送",
                         placeholder: busy ? "添加下一条消息…（输入 @ 引用项目文件）" : "继续对话…（输入 @ 引用项目文件）",
                         closed: false, canSend: !remote && conversation.canSend,
                         send: { Task { await model.replyInTerminal(session, thread: thread) } },
                         reclaim: reclaim, steer: turn.map { id in
                             { Task { await model.replyInTerminal(session, thread: thread, steer: id) } }
                         }, queueLabel: busy)
                .id(thread)
        }
        .frame(maxWidth: 780)
        .padding(.horizontal, 28).padding(.vertical, 14)
    }
}

extension ConversationSnapshot {
    var chatDisplay: ChatSnapshot {
        ChatSnapshot(messages: messages.map {
            .init(role: $0.role == .user ? .user : .assistant, text: $0.text)
        }, revision: messages.last?.id ?? "")
    }
}
