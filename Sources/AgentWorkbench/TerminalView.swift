import AppKit
import SwiftTerm
import SwiftUI
import UniformTypeIdentifiers

/// Accepts Finder file drops and inserts shell-safe paths into the active PTY.
/// The trailing space lets the user keep composing the command without running it.
@MainActor
final class FileDropTerminalView: LocalProcessTerminalView {
    var onLocalInput: (() -> Void)?
    var remotePTYSize: winsize?
    var remoteSizeIsActive: (() -> Bool)?
    override func getWindowSize() -> winsize {
        if remoteSizeIsActive?() == true, let size = remotePTYSize { return size }
        return super.getWindowSize()
    }
    override func insertText(_ string: Any, replacementRange: NSRange) {
        onLocalInput?()
        super.insertText(string, replacementRange: replacementRange)
    }
    private(set) var isSelectedForInput = false
    var attachmentDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/agent-workbench/attachments", isDirectory: true)

    func setSelected(_ selected: Bool) {
        isSelectedForInput = selected
        if selected {
            isHidden = false
            registerForDraggedTypes([.fileURL, .png, .tiff])
        } else {
            unregisterDraggedTypes()
            if let window, window.firstResponder === self { window.makeFirstResponder(nil) }
            isHidden = true
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard isSelectedForInput, !isHiddenOrHasHiddenAncestor,
              sender.draggingSourceOperationMask.contains(.copy),
              (!fileURLs(from: sender.draggingPasteboard).isEmpty ||
               NSImage.canInit(with: sender.draggingPasteboard)) else { return [] }
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        performFileDrop(from: sender.draggingPasteboard)
    }

    func performFileDrop(from pasteboard: NSPasteboard) -> Bool {
        guard isSelectedForInput, !isHiddenOrHasHiddenAncestor else { return false }
        var urls = fileURLs(from: pasteboard)
        if urls.isEmpty {
            do {
                if let image = try ClipboardAttachment.saveImage(from: pasteboard, in: attachmentDirectory) {
                    urls = [image]
                }
            } catch {
                if let window {
                    let alert = NSAlert(error: error)
                    alert.beginSheetModal(for: window)
                } else { NSSound.beep() }
                return true // Consume a failed image paste; never fall through to hidden text.
            }
        }
        guard !urls.isEmpty else { return false }
        onLocalInput?()
        window?.makeFirstResponder(self)
        pasteText(urls.map { Self.shellQuote($0.path) }.joined(separator: " ") + " ")
        return true
    }

    override func paste(_ sender: Any) {
        guard isSelectedForInput, !isHiddenOrHasHiddenAncestor else { return }
        onLocalInput?()
        if !performFileDrop(from: .general) { super.paste(sender) }
    }

    override func keyDown(with event: NSEvent) {
        guard isSelectedForInput, !isHiddenOrHasHiddenAncestor else { return }
        onLocalInput?()
        // CLI users also expect Ctrl+V to attach a screenshot on macOS.
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .control,
           event.charactersIgnoringModifiers?.lowercased() == "v",
           performFileDrop(from: .general) { return }
        super.keyDown(with: event)
    }

    private func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        (pasteboard.readObjects(forClasses: [NSURL.self],
                                options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    private static func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

@MainActor
final class EmbeddedTerminalControl: ObservableObject {
    nonisolated let replay = RemoteTerminalBuffer()
    private var terminalView: FileDropTerminalView?
    private var processDelegateObject: AnyObject?
    var existingView: FileDropTerminalView? { terminalView }

    func keepProcessDelegate(_ delegate: AnyObject) { processDelegateObject = delegate }
    private var isSelected = false
    private var appliedStyle: TerminalStyleSettings?

    func attach(_ view: FileDropTerminalView) {
        terminalView?.setSelected(false)
        terminalView = view
        appliedStyle = nil
        view.setSelected(isSelected)
        let buffer = replay
        view.setProcessByteHandler { buffer.append($0) }
        view.remoteSizeIsActive = { buffer.hasRemoteControl }
        view.onLocalInput = { [weak view] in
            buffer.release()
            if let view {
                var size = view.getWindowSize()
                _ = view.process.updateWindowSize(&size)
            }
        }
    }

    func detach(_ view: FileDropTerminalView) {
        view.setSelected(false)
        // The session owns its PTY even while no desktop window presents it.
    }

    func setSelected(_ selected: Bool) {
        isSelected = selected
        // Revoke old destinations in the same action as the tab selection.
        terminalView?.setSelected(selected)
    }

    func stop() {
        terminalView?.terminate()
    }

    func insertNativeCommand(_ command: String) -> Bool {
        guard isSelected, let view = terminalView, view.isSelectedForInput,
              !view.isHiddenOrHasHiddenAncestor, !command.contains("\n"), !command.contains("\r") else { return false }
        view.onLocalInput?()
        view.window?.makeFirstResponder(view)
        view.pasteText(command)
        return true
    }

    func remoteInput(_ bytes: Data, client: String, inputID: String) throws {
        guard let terminalView else { throw RemoteWorkbenchError.invalid("终端正在准备，请稍后重试") }
        if try replay.requireControl(client, inputID: inputID) {
            terminalView.process.send(data: Array(bytes)[...])
        }
    }

    func remoteResize(cols: Int, rows: Int, client: String) throws {
        guard let terminalView else { throw RemoteWorkbenchError.invalid("终端正在准备") }
        guard try replay.requireControl(client) else { return }
        var size = winsize(ws_row: UInt16(max(2, min(rows, 200))), ws_col: UInt16(max(10, min(cols, 400))), ws_xpixel: 0, ws_ypixel: 0)
        terminalView.remotePTYSize = size
        _ = terminalView.process.updateWindowSize(&size)
    }

    func apply(_ style: SharedTerminalStyle, palette: WorkbenchPalette, to view: FileDropTerminalView) {
        let settings = style.effectiveSettings(for: palette)
        guard appliedStyle != settings else { return }
        style.apply(to: view, palette: palette)
        appliedStyle = settings
    }

    func focus() {
        guard let terminalView, terminalView.isSelectedForInput,
              !terminalView.isHiddenOrHasHiddenAncestor else { return }
        terminalView.window?.makeFirstResponder(terminalView)
    }
}

struct EmbeddedAgentTerminal: NSViewRepresentable {
    @ObservedObject var control: EmbeddedTerminalControl
    @ObservedObject var style: SharedTerminalStyle
    @Environment(\.workbenchPalette) private var palette
    let launch: TerminalLaunchSpec?
    let onExit: (Int32?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(control: control, onExit: onExit)
    }

    func makeNSView(context: Context) -> FileDropTerminalView {
        if let view = control.existingView {
            view.processDelegate = context.coordinator
            control.keepProcessDelegate(context.coordinator)
            control.attach(view)
            control.apply(style, palette: palette, to: view)
            return view
        }
        let view = FileDropTerminalView(frame: .zero, font: style.font,
                                        options: TerminalOptions(scrollback: style.settings.scrollback))
        view.processDelegate = context.coordinator
        control.keepProcessDelegate(context.coordinator)
        control.attach(view)
        control.apply(style, palette: palette, to: view)

        if let launch {
            view.startProcess(executable: launch.executable,
                              args: launch.arguments,
                              environment: launch.environment,
                              currentDirectory: launch.workspace)
        } else {
            view.feed(text: "\u{1b}[2m选择客户端、模型和工作目录后，点击「启动」开始会话。\u{1b}[0m\r\n")
        }
        return view
    }

    func updateNSView(_ view: FileDropTerminalView, context: Context) {
        control.apply(style, palette: palette, to: view)
    }

    static func dismantleNSView(_ view: FileDropTerminalView, coordinator: Coordinator) {
        coordinator.control?.detach(view)
    }

    @MainActor
    final class Coordinator: NSObject, LocalProcessTerminalViewDelegate {
        weak var control: EmbeddedTerminalControl?
        private let onExit: (Int32?) -> Void

        init(control: EmbeddedTerminalControl, onExit: @escaping (Int32?) -> Void) {
            self.control = control
            self.onExit = onExit
        }

        func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

        func processTerminated(source: TerminalView, exitCode: Int32?) {
            onExit(exitCode)
        }

        func processFailedToStart(source: TerminalView, error: LocalProcessError) {
            onExit(127)
        }
    }
}

struct TerminalPanel: View {
    @ObservedObject var model: ManagerModel
    @ObservedObject var style: SharedTerminalStyle
    @Environment(\.workbenchPalette) private var palette
    let isFullScreen: Bool
    let onToggleFullScreen: () -> Void
    let isEmpty: Bool
    let onChooseWorkspace: () -> Void
    @State private var renameTarget: TerminalSession?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Circle()
                    .fill(model.selectedTerminal?.isRunning == true ? Color.accentColor : Color.secondary)
                    .frame(width: 7, height: 7)
                Text(model.selectedTerminal?.title ?? "终端工作区")
                    .lineLimit(1).truncationMode(.tail)
                    .font(.system(size: 13, weight: .semibold))
                if let session = model.selectedTerminal {
                    Button { renameTarget = session } label: { Image(systemName: "pencil") }
                        .buttonStyle(.borderless)
                        .help("重命名当前会话")
                        .accessibilityLabel("重命名当前会话")
                }
                Spacer()
                Text(model.selectedTerminal?.workspace ?? "每个标签运行独立进程")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let session = model.selectedTerminal, session.isRunning, session.chat == nil {
                    Button(role: .destructive) {
                        session.stop()
                    } label: {
                        Image(systemName: "stop.fill")
                    }
                    .buttonStyle(.borderless)
                    .help("停止当前标签中的 agent")
                }
                Button {
                    model.requestLaunch()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .disabled(!model.canLaunch)
                .help("按上方当前配置新建一个独立终端会话")
                Button {
                    model.showTerminalAppearance()
                } label: {
                    Image(systemName: "paintbrush")
                }
                .help("共享终端外观配置")
                Button {
                    onToggleFullScreen()
                } label: {
                    Image(systemName: isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }
                .buttonStyle(.borderless)
                .help(isFullScreen ? "退出终端全屏" : "终端全屏")
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
            .background(palette.color("mantle"))

            ProjectSessionTabs(items: model.terminalSessions.map {
                ProjectTabItem(id: $0.id, title: $0.title, detail: "\($0.workspaceName) · \($0.profileName)", running: $0.isRunning)
            }, selected: model.selectedTerminalID, palette: palette,
               select: model.selectTerminal,
               close: { id in if let session = model.terminalSessions.first(where: { $0.id == id }) { model.closeSession(session) } },
               move: model.moveTerminal,
               rename: { id in renameTarget = model.terminalSessions.first { $0.id == id } })
                .frame(height: model.terminalSessions.isEmpty ? 0 : 48)
                .background(palette.color("mantle"))
                .overlay(alignment: .bottom) { Divider() }

            if let session = model.selectedTerminal, session.client != .agy, session.chat == nil {
                HStack {
                    if session.client == .codex {
                        Picker("会话视图", selection: Binding(
                            get: { model.conversationTabs.contains(session.id) },
                            set: { model.showConversation($0, for: session) }
                        )) {
                            Text("终端").tag(false)
                            Text("回顾").tag(true)
                        }
                        .labelsHidden().pickerStyle(.segmented).frame(width: 118).controlSize(.small)
                    }
                    Spacer()
                    if model.conversationTabs.contains(session.id) {
                        Label("只读", systemImage: "eye")
                        Text(model.activity(session).label(running: session.isRunning))
                    } else {
                        CurrentSessionReasoning(model: model, session: session).id(session.id)
                    }
                }
                    .font(.caption)
                    .padding(.horizontal, 14).padding(.vertical, 5).background(palette.color("mantle"))
            }

            ZStack {
                if isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "terminal")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(Color(nsColor: NSColor(hex: style.effectiveSettings(for: palette).foreground)).opacity(0.58))
                        Text("准备运行")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Color(nsColor: NSColor(hex: style.effectiveSettings(for: palette).foreground)))
                        Text("选择模型和项目目录，然后启动一个 Agent 任务。")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(nsColor: NSColor(hex: style.effectiveSettings(for: palette).foreground)).opacity(0.7))
                        if model.workspace.isEmpty {
                            Button("选择项目目录", action: onChooseWorkspace)
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                    }
                }
                ForEach(model.terminalSessions.filter { $0.chat == nil }) { [model] session in
                    TerminalSessionPane(session: session, style: style,
                                        isSelected: model.selectedTerminalID == session.id && !model.conversationTabs.contains(session.id),
                                        onExit: { [weak model, weak session] code in
                                            if let session { model?.processDidExit(sessionID: session.id, exitCode: code) }
                                        })
                }
                if let session = model.selectedTerminal, let chat = session.chat {
                    ChatPane(chat: chat, client: session.client, model: session.model, project: session.workspaceName)
                        .id(session.id)
                } else if let session = model.selectedTerminal, model.conversationTabs.contains(session.id) {
                    ConversationPane(transcript: model.activity(session).transcript) {
                        model.showConversation(false, for: session)
                    }
                    .id(session.id)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: NSColor(hex: style.effectiveSettings(for: palette).background)))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: NSColor(hex: style.effectiveSettings(for: palette).background)))
        .sheet(item: $renameTarget) { session in
            TerminalRenameSheet(model: model, session: session)
        }
    }
}

private struct ConversationPane: View {
    let transcript: VerifiedTranscript?
    let showTerminal: () -> Void
    @Environment(\.workbenchPalette) private var palette
    @State private var atBottom = true

    var body: some View {
        Group {
            if let transcript, !transcript.snapshot.messages.isEmpty {
                messages(transcript.snapshot).id(transcript.id)
            } else {
                ContentUnavailableView {
                    Label(transcript == nil ? "尚未确认当前会话" : "还没有可显示的消息", systemImage: "text.bubble")
                } actions: {
                    Button("返回终端", action: showTerminal)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(palette.color("text"))
        .background(palette.color("base"))
    }

    private func messages(_ snapshot: ConversationSnapshot) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(snapshot.messages) { message in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(message.role == .user ? "你" : "Codex")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.color(message.role == .user ? "accent" : "teal"))
                            Text(verbatim: message.text)
                                .font(.system(size: 14)).lineSpacing(4).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    Color.clear.frame(height: 1).id("latest")
                        .onAppear { atBottom = true }
                        .onDisappear { atBottom = false }
                }
                .frame(maxWidth: 820)
                .padding(.horizontal, 24).padding(.vertical, 16)
                .frame(maxWidth: .infinity)
            }
            .onAppear { proxy.scrollTo("latest", anchor: .bottom) }
            .onChange(of: snapshot.messages.last?.id) { _, _ in
                if atBottom { proxy.scrollTo("latest", anchor: .bottom) }
            }
            .overlay(alignment: .bottomTrailing) {
                if !atBottom {
                    Button { proxy.scrollTo("latest", anchor: .bottom) } label: { Image(systemName: "arrow.down") }
                        .help("回到最新消息").padding(12)
                }
            }
        }
    }
}

private struct TerminalRenameSheet: View {
    @ObservedObject var model: ManagerModel
    let session: TerminalSession
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var reference: String
    @State private var rows: [LocalHistoryEntry] = []
    @State private var busy = false
    @State private var message = ""
    @FocusState private var focused: Bool

    init(model: ManagerModel, session: TerminalSession) {
        self.model = model
        self.session = session
        _title = State(initialValue: session.customTitle ?? "")
        _reference = State(initialValue: session.namedHistoryRef ?? "")
    }

    private func load() async {
        guard session.namedHistoryRef == nil else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await model.terminalRenameChoices(session)
            rows = result.rows
            reference = result.matched ?? ""
            message = ""
        } catch { message = error.localizedDescription }
    }

    private func save() {
        let target = reference.isEmpty ? nil : reference
        busy = true
        Task {
            defer { busy = false }
            do {
                try await model.renameTerminal(session, title: title, reference: target)
                dismiss()
            } catch { message = error.localizedDescription }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("重命名会话").font(.headline)
            Text(session.client.title + " · " + session.workspace).font(.caption).foregroundStyle(.secondary)
            TextField("会话名称", text: $title).focused($focused)
            if session.namedHistoryRef == nil {
                HStack {
                    Picker("同步到历史", selection: $reference) {
                        Text("自动关联当前会话").tag("")
                        ForEach(rows) { row in
                            Text(row.title + " · " + row.updatedDate.formatted() + " · " + String(row.sessionID.suffix(8))).tag(row.history_ref)
                        }
                    }
                    Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                        .help("重新查找当前对话")
                }
                if reference.isEmpty {
                    Text(rows.isEmpty ? "可先保存标签名。保持标签打开，工作台识别到对应的历史记录后会自动同步。" : "选中对应对话可立即同步，也可等待工作台自动识别。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !message.isEmpty { Text(message).font(.caption).foregroundStyle(.red) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存", action: save).keyboardShortcut(.defaultAction)
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || title.unicodeScalars.count > 180)
            }
        }
        .padding(20).frame(width: 460).disabled(busy)
        .task { focused = true; await load() }
    }
}

private struct TerminalSessionPane: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject var style: SharedTerminalStyle
    let isSelected: Bool
    let onExit: (Int32?) -> Void

    var body: some View {
        EmbeddedAgentTerminal(control: session.control, style: style, launch: session.launchSpec, onExit: onExit)
            .id(session.id)
            .opacity(isSelected ? 1 : 0)
            .allowsHitTesting(isSelected)
            .accessibilityHidden(!isSelected)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: isSelected, initial: true) { _, selected in
                if selected { DispatchQueue.main.async { session.control.focus() } }
            }
    }
}
