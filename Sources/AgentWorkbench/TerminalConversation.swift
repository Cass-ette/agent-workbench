import SwiftUI

/// Only queue text on an already verified Codex thread. This never owns a second
/// session and never writes to the (possibly hidden) terminal's input buffer.
@MainActor
final class TerminalConversation: ObservableObject {
    struct Submission: Encodable {
        let terminal: TranscriptRequest
        let thread_id: String
        let input_id: String
        let text: String
    }

    struct Receipt: Decodable {
        let thread_id: String
        let input_id: String
    }

    @Published var draft = ""
    @Published private(set) var pending = false
    @Published private(set) var queued: [Submission] = []
    @Published private(set) var error = ""
    private(set) var threadID: String?
    private var received: [String] = []
    private var attempt: String?

    var canSend: Bool {
        threadID != nil && !pending && queued.count < 32 && !draft.contains("\0")
            && draft.utf8.count <= ChatAction.textLimit
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func observe(_ transcript: VerifiedTranscript) {
        if threadID != transcript.id {
            // /new or /resume in the same PTY changes the conversation.
            threadID = transcript.id
            attempt = nil
            pending = false
            draft = ""
            error = ""
            queued = []
        }
        received = transcript.snapshot.receivedInputs
        if queued.contains(where: { received.contains($0.input_id) }) {
            queued.removeAll { received.contains($0.input_id) }
        }
    }

    func submit(to terminal: TranscriptRequest, thread: String,
                using send: (Submission) async throws -> Receipt) async {
        guard canSend, thread == threadID else { return }
        let id = UUID().uuidString.lowercased()
        let request = Submission(terminal: terminal, thread_id: thread, input_id: id, text: draft)
        attempt = id
        pending = true
        error = ""
        defer {
            if attempt == id {
                pending = false
                attempt = nil
            }
        }
        do {
            let reply = try await send(request)
            guard attempt == id else { return }
            guard reply.thread_id == thread, reply.input_id == id else {
                error = "未确认发送结果，请先到终端核对。"
                return
            }
            if !received.contains(id) { queued.append(request) }
            if draft == request.text { draft = "" }
        } catch {
            if attempt == id { self.error = error.localizedDescription }
        }
    }
}

struct TerminalConversationPane: View {
    @ObservedObject var model: ManagerModel
    @ObservedObject var session: TerminalSession
    @ObservedObject var conversation: TerminalConversation
    @Environment(\.workbenchPalette) private var palette
    private var activity: SessionActivity { model.activity(session) }

    private func showTerminal() { model.showConversation(false, for: session) }

    var body: some View {
        VStack(spacing: 0) {
            if let transcript = activity.transcript {
                if transcript.snapshot.messages.isEmpty {
                    ContentUnavailableView("等待 Codex 消息", systemImage: "text.bubble")
                } else {
                    ChatTimeline(state: transcript.snapshot.chatDisplay, client: .codex)
                        .id(transcript.id)
                }
                if session.isRunning {
                    composer(thread: transcript.id)
                } else {
                    Text("终端已退出").foregroundStyle(.secondary).padding()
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
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(palette.color("text"))
        .background(palette.color("base"))
    }

    private func composer(thread: String) -> some View {
        let busy = activity.phase == .working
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
                DisclosureGroup("已排队 · \(conversation.queued.count)") {
                    ForEach(conversation.queued, id: \.input_id) { item in
                        Text(verbatim: item.text).lineLimit(2).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.font(.callout)
            }
            ChatComposer(draft: $conversation.draft, client: .codex, model: session.model,
                         status: remote ? "移动端控制中" : conversation.pending ? "正在提交" : busy ? "本轮结束后发送" : "⌘ ↩ 发送",
                         placeholder: busy ? "添加下一条消息…" : "继续对话…",
                         closed: false, canSend: !remote && conversation.canSend,
                         send: { Task { await model.replyInTerminal(session, thread: thread) } },
                         reclaim: reclaim)
            HStack {
                Spacer()
                Button("前往终端审批或停止", action: showTerminal)
                    .buttonStyle(.borderless).font(.caption).foregroundStyle(palette.color("muted"))
            }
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
