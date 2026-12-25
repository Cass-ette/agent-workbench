import SwiftUI
import UniformTypeIdentifiers

struct ChatPane: View {
    @ObservedObject var chat: ChatSession
    let client: ClientKind
    let model: String
    let workspace: String
    private var project: String { URL(fileURLWithPath: workspace).lastPathComponent }
    @Environment(\.workbenchPalette) private var palette
    private var state: ChatSnapshot { chat.snapshot }

    var body: some View {
        VStack(spacing: 0) {
            if state.messages.isEmpty && state.activities.isEmpty && state.diff.isEmpty {
                VStack(spacing: 12) {
                    HarnessIcon(client: client)
                    Text("在 \(project) 中开始对话").font(.title3.weight(.medium))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ChatTimeline(position: chat.readingPosition, state: state, client: client, workspace: workspace)
            }
            VStack(alignment: .leading, spacing: 10) {
                if let approval = state.approval, !state.closed {
                    approvalCard(approval)
                }
                let error = chat.localError.isEmpty ? state.error : chat.localError
                if !error.isEmpty {
                    ScrollView {
                        Text(verbatim: error).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 65)
                    .foregroundStyle(palette.color("red"))
                }
                if !chat.queued.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("\(chat.queuePaused ? "队列暂停" : "排队中") · \(chat.queued.count)/10").font(.caption.weight(.semibold))
                            Spacer()
                            if chat.queuePaused {
                                Button("核对后继续") { chat.retryQueue() }
                                    .disabled(chat.pending != nil || chat.lease.hasRemoteControl || state.closed)
                            }
                        }
                        ScrollView {
                            VStack {
                                ForEach(chat.queued) { item in
                                    HStack(spacing: 8) {
                                        Text(item.text.isEmpty ? "附件" : item.text).lineLimit(1)
                                        if !item.attachments.isEmpty {
                                            Text("· \(item.attachments.count) 个附件").foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Button("移除") { chat.removeQueued(item.id) }.disabled(chat.pending != nil)
                                    }
                                    .font(.caption)
                                }
                            }
                        }.frame(height: min(104, CGFloat(chat.queued.count) * 30))
                    }
                    .padding(10)
                    .background(palette.color("surface0").opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
                }
                composer
            }
            .frame(maxWidth: 780)
            .padding(.horizontal, 28).padding(.vertical, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(palette.color("text"))
        .background(palette.color("base"))
    }

    private func approvalCard(_ request: ChatSnapshot.Approval) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("需要你批准这项操作", systemImage: "hand.raised").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if !request.reason.isEmpty { Text(verbatim: request.reason) }
                    Text(verbatim: request.command).font(.system(.body, design: .monospaced))
                }
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 100)
            HStack {
                Spacer()
                Button("拒绝") { chat.perform(.decision(request: request.id, allow: false)) }
                Button("允许一次") { chat.perform(.decision(request: request.id, allow: true)) }
                    .buttonStyle(.borderedProminent)
            }
            .disabled(chat.pending != nil)
        }
        .padding(14)
        .background(palette.color("peach").opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.color("peach").opacity(0.65)))
    }

    private var status: String {
        if state.closed { return "对话已结束" }
        if let pending = chat.pending {
            switch pending {
            case .send: return "正在发送"
            case .stop: return "正在停止"
            case .decision: return "正在提交决定"
            }
        }
        switch state.phase {
        case .starting: return "正在连接"
        case .approval: return "待审批"
        case .working: return "处理中 · 回车排队"
        case .failed: return "本轮失败"
        case .interrupted: return "已停止"
        case .idle: return "⌘ ↩ 发送"
        }
    }

    private func send() {
        if chat.canQueueDraft { chat.enqueueDraft(); return }
        guard chat.canSendDraft else { return }
        chat.perform(.send(id: UUID().uuidString, text: chat.draft, attachments: chat.attachments))
    }

    private var composer: some View {
        let turn = state.turn_id
        let interrupt: (() -> Void)? = state.busy ? { chat.perform(.stop(turn: turn)) } : nil
        let reclaim: (() -> Void)? = chat.lease.hasRemoteControl ? { chat.reclaim() } : nil
        let canSubmit = chat.canSendDraft || chat.canQueueDraft
        return ChatComposer(draft: $chat.draft, attachments: $chat.attachments, client: client, model: state.model.isEmpty ? model : state.model,
                            workspace: workspace,
                            status: status, placeholder: state.messages.isEmpty ? "想完成什么？（输入 @ 引用项目文件）" : "继续对话…（输入 @ 引用项目文件）",
                            closed: state.closed, canSend: canSubmit, send: send,
                            reclaim: reclaim, stop: interrupt,
                            interruptAndSend: state.canStop ? { chat.enqueueDraft(interrupt: true) } : nil,
                            canStop: state.canStop && chat.pending == nil,
                            canQueue: chat.canQueueDraft)
    }
}

struct ChatTimeline: View {
    let position: ChatReadingPosition
    let state: ChatSnapshot
    let client: ClientKind
    let workspace: String
    @Environment(\.workbenchPalette) private var palette
    @State private var atBottom = true
    @State private var pageHeight: CGFloat = 1
    @State private var scrollToLatestToken = 0
    @State private var useNativeFallback = false
    @State private var requestedPath: String?
    @State private var document: ConversationFile?
    @State private var linkError = ""

    private func openLink(_ link: ChatLink) {
        linkError = ""
        switch link {
        case .web(let url):
            if !NSWorkspace.shared.open(url) { linkError = "无法打开网页。" }
        case .file(let path):
            if let document, !path.hasPrefix("/") {
                requestedPath = document.url.deletingLastPathComponent().path + "/" + path
            } else {
                requestedPath = path
            }
        }
    }

    var body: some View {
        Group {
            if let page = ChatMarkdownView.pageURL, !useNativeFallback, !state.messages.isEmpty {
                VStack(spacing: 0) {
                    ChatMarkdownView(messages: state.messages, client: client, palette: palette, page: page,
                                     height: $pageHeight, failed: $useNativeFallback, scrollable: true,
                                     scrollToLatestToken: scrollToLatestToken,
                                     onFollowingChange: { following in
                                         if atBottom != following { atBottom = following }
                                     },
                                     onLink: openLink)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay(alignment: .bottomTrailing) {
                            if !atBottom {
                                Button {
                                    position.top = nil
                                    atBottom = true
                                    scrollToLatestToken += 1
                                } label: {
                                    Image(systemName: "arrow.down")
                                }
                                .buttonStyle(.bordered).controlSize(.small)
                                .help("回到最新消息").padding(14)
                            }
                        }
                    if !state.activities.isEmpty || !state.diff.isEmpty {
                        ScrollView {
                            ChatDetails(activities: state.activities, diff: state.diff)
                                .id(state.last_input_id)
                                .frame(maxWidth: 780)
                                .padding(.horizontal, 28).padding(.vertical, 8)
                                .frame(maxWidth: .infinity)
                        }
                        .frame(maxHeight: 220)
                    }
                }
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 22) {
                            ForEach(state.messages.indices, id: \.self) { i in
                                let message = state.messages[i]
                                if message.role == .user {
                                    Text(verbatim: message.text).font(.system(size: 14)).lineSpacing(4)
                                        .textSelection(.enabled)
                                        .padding(.horizontal, 16).padding(.vertical, 12)
                                        .background(palette.color("surface0").opacity(0.7),
                                                    in: UnevenRoundedRectangle(topLeadingRadius: 18, bottomLeadingRadius: 18,
                                                                               bottomTrailingRadius: 5, topTrailingRadius: 18))
                                        .padding(.leading, 56)
                                        .frame(maxWidth: .infinity, alignment: .trailing)
                                } else {
                                    VStack(alignment: .leading, spacing: 12) {
                                        HStack(spacing: 7) {
                                            HarnessIcon(client: client)
                                            Text(client.title).font(.system(size: 13, weight: .semibold))
                                            Spacer()
                                            ChatCopyButton(text: message.text)
                                        }
                                        ChatMarkdown(text: message.text).equatable()
                                            .environment(\.openURL, OpenURLAction { url in
                                                guard let link = ChatLink(url.absoluteString) else { return .discarded }
                                                openLink(link)
                                                return .handled
                                            })
                                    }
                                }
                            }
                            if !state.activities.isEmpty || !state.diff.isEmpty {
                                ChatDetails(activities: state.activities, diff: state.diff)
                                    .id(state.last_input_id)
                            }
                            Color.clear.frame(height: 1).id("latest")
                        }
                        .frame(maxWidth: 780)
                        .padding(.horizontal, 28).padding(.top, 24)
                        .frame(maxWidth: .infinity)
                        .background(ChatScrollTracker(position: position, following: $atBottom))
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if !atBottom {
                            Button { position.top = nil; atBottom = true; scroll.scrollTo("latest", anchor: .bottom) } label: {
                                Image(systemName: "arrow.down")
                            }
                            .help("回到最新消息").padding(12)
                        }
                    }
                }
            }
        }
        .task(id: requestedPath) {
            guard let path = requestedPath else { return }
            do {
                let file = try await Task.detached(priority: .userInitiated) { [workspace] in
                    try ConversationFile.read(workspace: workspace, path: path, allowReveal: true)
                }.value
                guard !Task.isCancelled else { return }
                if file.text != nil { document = file }
                else { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
            } catch {
                guard !Task.isCancelled else { return }
                linkError = error.localizedDescription
            }
            requestedPath = nil
        }
        .sheet(item: $document, onDismiss: { requestedPath = nil; linkError = "" }) { file in
            ChatFilePreview(file: file, client: client, linkError: $linkError, openLink: openLink)
                .id(file.id)
        }
        .alert("无法打开链接", isPresented: Binding(get: { !linkError.isEmpty && document == nil },
                                                   set: { if !$0 { linkError = "" } })) {
            Button("好") { linkError = "" }
        } message: { Text(verbatim: linkError) }
    }
}

private struct ChatFilePreview: View {
    let file: ConversationFile
    let client: ClientKind
    @Binding var linkError: String
    let openLink: (ChatLink) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workbenchPalette) private var palette
    @State private var height: CGFloat = 1
    @State private var failed = false

    var body: some View {
        let content = file.text ?? ""
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: file.url.lastPathComponent).font(.headline).lineLimit(1)
                Spacer()
                Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding()
            Divider()
            if !linkError.isEmpty {
                Text(verbatim: linkError).foregroundStyle(palette.color("red")).padding()
            }
            if content.isEmpty {
                Text("文件为空").padding()
            } else if file.isMarkdown, !failed, let page = ChatMarkdownView.pageURL {
                ChatMarkdownView(messages: [.init(role: .assistant, text: content)], client: client,
                                 palette: palette, page: page, height: $height, failed: $failed,
                                 preview: true, scrollable: true, onLink: openLink)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    Text(verbatim: content).textSelection(.enabled).lineSpacing(4)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(22)
                }
            }
        }
        .frame(minWidth: 440, idealWidth: 700, minHeight: 320, idealHeight: 540)
        .foregroundStyle(palette.color("text")).background(palette.color("base"))
    }
}

struct ChatActivityItem: Equatable {
    enum Kind: String, Equatable {
        case read, edit, command, search, other
        var label: String {
            switch self {
            case .read: "读取"
            case .edit: "编辑"
            case .command: "命令"
            case .search: "搜索"
            case .other: "操作"
            }
        }
        var icon: String {
            switch self {
            case .read: "doc.text"
            case .edit: "pencil.line"
            case .command: "terminal"
            case .search: "magnifyingglass"
            case .other: "wrench"
            }
        }
        var tintKey: String {
            switch self {
            case .read: "green"
            case .edit: "peach"
            case .command: "accent"
            case .search: "teal"
            case .other: "muted"
            }
        }
    }

    let kind: Kind
    let detail: String

    static func classify(_ raw: String) -> ChatActivityItem {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let commandPrefixes = ["运行", "执行", "命令", "终端", "run ", "exec ", "bash ", "sh ", "shell ", "cmd ", "command:", "$ "]
        let editPrefixes = ["编辑", "修改", "写入", "创建", "删除", "更新", "应用补丁", "补丁", "文件改动", "edit ", "write ", "patch ", "apply_patch", "apply patch", "create ", "delete ", "update ", "file change"]
        let readPrefixes = ["读取", "查看", "打开", "阅读", "read ", "view ", "open ", "inspect ", "cat "]
        let searchPrefixes = ["搜索", "查找", "检索", "联网", "search ", "grep ", "rg ", "find ", "glob ", "web "]
        if commandPrefixes.contains(where: { lower.hasPrefix($0) }) { return ChatActivityItem(kind: .command, detail: trimmed) }
        if editPrefixes.contains(where: { lower.hasPrefix($0) }) { return ChatActivityItem(kind: .edit, detail: trimmed) }
        if readPrefixes.contains(where: { lower.hasPrefix($0) }) { return ChatActivityItem(kind: .read, detail: trimmed) }
        if searchPrefixes.contains(where: { lower.hasPrefix($0) }) { return ChatActivityItem(kind: .search, detail: trimmed) }
        return ChatActivityItem(kind: .other, detail: trimmed)
    }

    static func summary(of items: [ChatActivityItem]) -> String {
        var counts: [Kind: Int] = [:]
        for item in items { counts[item.kind, default: 0] += 1 }
        var parts: [String] = []
        if let n = counts[.edit], n > 0 { parts.append("编辑 \(n)") }
        if let n = counts[.command], n > 0 { parts.append("命令 \(n)") }
        if let n = counts[.read], n > 0 { parts.append("读取 \(n)") }
        if let n = counts[.search], n > 0 { parts.append("搜索 \(n)") }
        return parts.joined(separator: " · ")
    }
}

struct ChatAtMention: Equatable {
    let startIndex: String.Index
    let query: String

    static func extract(from text: String) -> ChatAtMention? {
        guard !text.isEmpty else { return nil }
        var idx = text.endIndex
        while idx > text.startIndex {
            let prev = text.index(before: idx)
            let ch = text[prev]
            if ch == "@" {
                let validBoundary: Bool
                if prev == text.startIndex {
                    validBoundary = true
                } else {
                    let before = text[text.index(before: prev)]
                    validBoundary = before.isWhitespace || "([{\",;:'".contains(before)
                }
                guard validBoundary else { return nil }
                let query = String(text[idx..<text.endIndex])
                guard query.count <= 120, !query.contains(where: \.isWhitespace) else { return nil }
                return ChatAtMention(startIndex: prev, query: query)
            }
            if ch.isWhitespace { return nil }
            idx = prev
        }
        return nil
    }

    func applying(path: String, to text: String) -> String {
        String(text[..<startIndex]) + "@\(path) "
    }
}

struct ChatComposer: View {
    @Binding var draft: String
    @Binding var attachments: [ChatAttachment]
    let client: ClientKind
    let model: String
    var workspace: String = ""
    let status: String
    let placeholder: String
    let closed: Bool
    let canSend: Bool
    let send: () -> Void
    var reclaim: (() -> Void)?
    var stop: (() -> Void)?
    var interruptAndSend: (() -> Void)?
    var canStop = false
    var canQueue = false
    var steer: (() -> Void)?
    var queueLabel = false
    @Environment(\.workbenchPalette) private var palette
    @State private var focused = false
    @State private var dragging = false
    @State private var attachmentError = ""
    @State private var mentionFiles: [String] = []
    @State private var dismissedMention = false

    private var activeMention: ChatAtMention? {
        guard !closed, !workspace.isEmpty, !dismissedMention else { return nil }
        return ChatAtMention.extract(from: draft)
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.resolvesAliases = true
        panel.prompt = "添加"
        guard panel.runModal() == .OK else { return }
        do {
            attachments = try ChatAttachment.adding(panel.urls, to: attachments)
            attachmentError = ""
        } catch { attachmentError = error.localizedDescription }
    }

    private func attach(_ board: NSPasteboard) -> Bool {
        guard !closed else { return false }
        do {
            guard let next = try ChatAttachment.pasted(board, into: attachments) else { return false }
            attachments = next
            attachmentError = ""
        } catch { attachmentError = error.localizedDescription }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let mention = activeMention, !mentionFiles.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("引用项目文件").font(.caption2).foregroundStyle(.secondary)
                        Spacer()
                        Button("收起") { dismissedMention = true; mentionFiles = [] }
                            .buttonStyle(.borderless).font(.caption2)
                    }.padding(.horizontal, 6)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(mentionFiles, id: \.self) { path in
                                Button {
                                    draft = mention.applying(path: path, to: draft)
                                    mentionFiles = []
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "doc.text").font(.caption).foregroundStyle(palette.color("accent"))
                                        Text(verbatim: path).font(.system(size: 12, design: .monospaced))
                                            .lineLimit(1).truncationMode(.middle)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(palette.color("mantle"), in: RoundedRectangle(cornerRadius: 6))
                                    .contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }.frame(maxHeight: 140)
                }
                .padding(6)
                .background(palette.color("surface0").opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
            }
            if !attachments.isEmpty { ChatAttachmentStrip(items: $attachments) }
            if !attachmentError.isEmpty {
                Text(verbatim: attachmentError).font(.caption).foregroundStyle(palette.color("red"))
            }
            ZStack(alignment: .topLeading) {
                if draft.isEmpty {
                    Text(placeholder).font(.system(size: 15)).foregroundStyle(palette.color("muted"))
                        .allowsHitTesting(false)
                }
                ChatDraftField(draft: $draft, focused: $focused, placeholder: placeholder,
                               closed: closed, attach: attach, send: { if canSend { send() } })
            }
            HStack(spacing: 9) {
                Button(action: chooseFiles) {
                    Image(systemName: "paperclip").font(.system(size: 15)).frame(width: 25, height: 26)
                }
                .buttonStyle(.plain).disabled(closed || attachments.count >= ChatAttachment.limit)
                .help("添加图片或文件，也可拖放或粘贴截图").accessibilityLabel("添加图片或文件")
                HarnessIcon(client: client)
                Text(model).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                if draft.utf8.count > ChatAction.textLimit {
                    Text("消息超过 16 KiB").foregroundStyle(palette.color("red"))
                }
                if let reclaim {
                    Button("收回控制") { reclaim() }
                        .help("移动端正在控制此会话。在电脑操作也会收回控制。")
                }
                Text(status).lineLimit(1)
                if let steer {
                    Button("本轮补充", action: steer).disabled(!canSend)
                        .help("立即补充当前任务，不停止本轮")
                }
                if let stop {
                    if canQueue {
                        Button("排队发送") { send() }
                            .disabled(!canQueue)
                    }
                    if let interruptAndSend {
                        Button("停止并发送") { interruptAndSend() }
                            .disabled(!canQueue)
                    }
                    Button { stop() } label: {
                        Image(systemName: "stop.fill").frame(width: 34, height: 34)
                            .background(palette.color("surface0"), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canStop)
                    .help("停止本轮，保留会话").accessibilityLabel("停止本轮")
                } else {
                    Button { send() } label: {
                        Image(systemName: "arrow.up").font(.system(size: 16, weight: .semibold))
                            .frame(width: 34, height: 34)
                            .foregroundStyle(palette.color(canSend ? "onAccent" : "muted"))
                            .background(palette.color(canSend ? "accent" : "surface0"), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canSend)
                    .help(queueLabel ? "排队发送" : "发送消息").accessibilityLabel(queueLabel ? "排队发送" : "发送消息")
                }
            }
            .font(.system(size: 12)).foregroundStyle(palette.color("muted"))
        }
        .padding(.horizontal, 17).padding(.top, 16).padding(.bottom, 12)
        .overlay(RoundedRectangle(cornerRadius: 19).stroke(palette.color(dragging || focused ? "accent" : "surface2").opacity(0.72)))
        .onDrop(of: [UTType.fileURL, .image], isTargeted: $dragging) { _ in
            attach(NSPasteboard(name: .drag))
        }
        .onChange(of: draft) { _, next in
            if ChatAtMention.extract(from: next) == nil { dismissedMention = false }
        }
        .task(id: "\(workspace)|\(activeMention?.query ?? "\0")") {
            guard let mention = activeMention else { mentionFiles = []; return }
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            let dir = workspace
            let query = mention.query
            let files = await Task.detached(priority: .utility) {
                GitWorkspace.listFiles(workspace: dir, query: query, limit: 12)
            }.value
            guard !Task.isCancelled, activeMention?.query == query else { return }
            mentionFiles = files
        }
    }
}

private struct ChatCopyButton: View {
    let text: String
    @State private var copied = false
    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(text, forType: .string)
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(.borderless).help("复制").accessibilityLabel("复制")
        .task(id: copied) {
            if copied {
                try? await Task.sleep(for: .seconds(1))
                copied = false
            }
        }
    }
}

private struct ChatDetails: View {
    let activities: [String]
    let diff: String
    @Environment(\.workbenchPalette) private var palette
    var body: some View {
        let items = activities.map(ChatActivityItem.classify)
        let summary = ChatActivityItem.summary(of: items)
        VStack(alignment: .leading, spacing: 10) {
            if !items.isEmpty {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(items.indices, id: \.self) { index in
                            let item = items[index]
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: item.kind.icon)
                                    .font(.caption)
                                    .foregroundStyle(palette.color(item.kind.tintKey))
                                    .frame(width: 14, alignment: .center)
                                    .padding(.top, 2)
                                Text(item.kind.label)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(palette.color(item.kind.tintKey))
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(palette.color("base"), in: RoundedRectangle(cornerRadius: 4))
                                Text(verbatim: item.detail)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.color("text"))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(palette.color("base"), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                } label: {
                    Label("本轮操作 · \(items.count)" + (summary.isEmpty ? "" : "（\(summary)）"), systemImage: "checklist")
                        .font(.callout)
                }
                .padding(10)
                .background(palette.color("mantle"), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.color("surface1")))
            }
            if !diff.isEmpty {
                DisclosureGroup {
                    ChatCode(language: "diff", text: diff)
                } label: {
                    Label("本轮文件改动", systemImage: "doc.badge.plus")
                }
                .padding(12)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.color("surface1")))
            }
        }
        .foregroundStyle(palette.color("muted"))
    }
}

private struct ChatCode: View {
    let language: String
    let text: String
    @Environment(\.workbenchPalette) private var palette
    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text(verbatim: language).lineLimit(1).foregroundStyle(palette.color("muted"))
                Spacer()
                ChatCopyButton(text: text)
            }
            ScrollView(.horizontal) {
                if language == "diff" {
                    let lines = text.components(separatedBy: "\n")
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(lines.indices, id: \.self) { index in
                            let line = lines[index]
                            let color = palette.color(line.hasPrefix("+") ? "green" : line.hasPrefix("-") ? "red" : "text")
                            Text(verbatim: line).foregroundStyle(color)
                                .padding(.vertical, 2).frame(maxWidth: .infinity, alignment: .leading)
                                .background(color.opacity(line.hasPrefix("+") || line.hasPrefix("-") ? 0.1 : 0))
                        }
                    }
                } else {
                    Text(verbatim: text).lineSpacing(3)
                }
            }
            .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
        }
        .padding(12)
        .background(palette.color("mantle"), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct ChatMarkdown: View, Equatable {
    let text: String
    struct Block: Equatable {
        let language: String?
        let text: String
    }
    nonisolated static func blocks(_ text: String) -> [Block] {
        var result: [Block] = []
        var lines = [String]()
        var language: String?
        func flush() {
            while lines.last == "" { lines.removeLast() }
            if !lines.isEmpty { result.append(Block(language: language, text: lines.joined(separator: "\n"))) }
            lines.removeAll(keepingCapacity: true)
        }
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let marker = String(repeating: "\u{60}", count: 3)
            if trimmed.hasPrefix(marker) {
                flush()
                language = language == nil ? String(trimmed.dropFirst(3)) : nil
            } else if !lines.isEmpty || language != nil || !line.isEmpty {
                lines.append(line)
            }
        }
        flush()
        return result
    }
    var body: some View {
        let blocks = Self.blocks(text)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks.indices, id: \.self) { index in
                let block = blocks[index]
                if let language = block.language {
                    ChatCode(language: language, text: block.text)
                } else {
                    let markdown = try? AttributedString(markdown: block.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
                    Text(markdown ?? AttributedString(block.text))
                        .font(.system(size: 14)).lineSpacing(5).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}
