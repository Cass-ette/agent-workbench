import AppKit
import SwiftTerm
import SwiftUI
import UniformTypeIdentifiers

/// Accepts Finder file drops and inserts shell-safe paths into the active PTY.
/// The trailing space lets the user keep composing the command without running it.
@MainActor
final class FileDropTerminalView: LocalProcessTerminalView {
    var acceptsLocalPaths = true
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
            if acceptsLocalPaths { registerForDraggedTypes([.fileURL, .png, .tiff]) }
        } else {
            unregisterDraggedTypes()
            if let window, window.firstResponder === self { window.makeFirstResponder(nil) }
            isHidden = true
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard acceptsLocalPaths, isSelectedForInput, !isHiddenOrHasHiddenAncestor,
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
        if !acceptsLocalPaths {
            if !urls.isEmpty || NSImage.canInit(with: pasteboard) { NSSound.beep(); return true }
            return false
        }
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

    enum InteractionKey: String, CaseIterable {
        case up = "\u{1b}[A", down = "\u{1b}[B", escape = "\u{1b}", enter = "\r"
        var title: String {
            switch self {
            case .up: "↑"
            case .down: "↓"
            case .escape: "Esc"
            case .enter: "回车"
            }
        }
    }

    @discardableResult
    func sendVisibleKey(_ key: InteractionKey) -> Bool {
        guard isSelected, let view = terminalView, view.isSelectedForInput, !view.isHiddenOrHasHiddenAncestor,
              view.window != nil, !replay.hasRemoteControl else { return false }
        view.onLocalInput?()
        focus()
        view.send(txt: key.rawValue)
        return true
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
    var acceptsLocalPaths = true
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
        view.acceptsLocalPaths = acceptsLocalPaths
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
    @Binding var isSetupCollapsed: Bool
    let isEmpty: Bool
    let onChooseWorkspace: () -> Void
    let gitStatus: GitStatusSnapshot
    @Binding var isDiffPresented: Bool
    let onRefreshGit: () -> Void
    @State private var renameTarget: TerminalSession?
    @State private var routePopoverSessionID: UUID?
    @State private var mountedConversations: Set<UUID> = []

    private func dotColor(_ kind: SessionStatusDotKind) -> SwiftUI.Color {
        switch kind {
        case .running: palette.color("green")
        case .approval: palette.color("peach")
        case .unread: palette.color("accent")
        case .failed: palette.color("red")
        case .ended: palette.color("overlay0")
        }
    }

    var body: some View {
        let activeSession = model.selectedTerminal
        let activeDot = activeSession.map { model.activity($0).dotKind(running: $0.isRunning) } ?? .ended
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Circle()
                    .fill(dotColor(activeDot))
                    .frame(width: 8, height: 8)
                Text(activeSession?.title ?? "终端工作区")
                    .lineLimit(1).truncationMode(.tail)
                    .font(.system(size: 13, weight: .semibold))
                if let session = activeSession,
                   let parentTitle = session.forkSourceTitle, !parentTitle.isEmpty {
                    let route = (session.forkSourceProfile.map { !$0.isEmpty && $0 != session.profileName ? "\($0) → \(session.profileName)" : "" } ?? "")
                    Button {
                        model.jumpToForkSource(ref: session.forkSourceRef, sessionID: session.forkSourceID)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.turn.down.right").font(.system(size: 10, weight: .semibold))
                            Text(parentTitle).lineLimit(1).truncationMode(.tail)
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(palette.color("accent"))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(palette.color("accent").opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: 168, alignment: .leading)
                    .help("分支自「\(parentTitle)」" + (route.isEmpty ? "" : "（\(route)）") + "\n点击跳转到源对话")
                }
                if let session = activeSession, session.sshHost == nil {
                    Button { renameTarget = session } label: { Image(systemName: "pencil") }
                        .buttonStyle(.borderless)
                        .help("重命名当前会话")
                        .accessibilityLabel("重命名当前会话")
                    if session.client == .codex {
                        ResumeCommandButton(model: model, session: session).id(session.id)
                    }
                }
                Spacer()
                if let session = activeSession {
                    if session.profileID.hasPrefix("route-"), let route = model.routes.first(where: { $0.id == session.profileID }) {
                        routeStatusPill(session: session, route: route)
                    } else {
                        Text("\(session.profileName) · \(session.model)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(palette.color("surface0").opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help("\(session.profileName) · \(session.permissions) · \(session.workspace)")
                    }
                } else {
                    Text("每个标签运行独立进程")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                if let session = activeSession, session.sshHost == nil, session.client == .codex, session.chat == nil {
                    Picker("会话视图", selection: Binding(
                        get: { model.conversationTabs.contains(session.id) },
                        set: { model.showConversation($0, for: session) }
                    )) {
                        Text("终端").tag(false)
                        Text("对话").tag(true)
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 116).controlSize(.small)
                    .help("切换终端与图形对话 (⌘⇧M)")
                    Button {
                        model.showConversation(!model.conversationTabs.contains(session.id), for: session)
                    } label: { EmptyView() }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                    .frame(width: 0, height: 0).opacity(0)
                    .accessibilityHidden(true)
                }
                if let session = activeSession, session.sshHost == nil {
                    Button {
                        Task { await model.openForkForSession(session) }
                    } label: {
                        Label(model.isResolvingFork ? "核对中…" : "换 API 继续", systemImage: "arrow.triangle.branch")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(model.isResolvingFork)
                    .help("把当前对话上下文分支到另一套 API 配置或模型继续，原对话完整保留")
                }
                if activeSession?.sshHost == nil && !(activeSession?.workspace ?? model.workspace).isEmpty {
                    Button {
                        isDiffPresented.toggle()
                        onRefreshGit()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "doc.text.magnifyingglass")
                            Text(gitStatus.isRepo ? gitStatus.branch : "变更").lineLimit(1)
                            if gitStatus.isRepo && !gitStatus.files.isEmpty {
                                Text("\(gitStatus.files.count)")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .foregroundStyle(palette.color("onAccent"))
                                    .background(palette.color("accent"), in: Capsule())
                            }
                        }.font(.caption)
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                    .tint(isDiffPresented ? palette.color("accent") : nil)
                    .help(gitStatus.isRepo ? "Git 分支 \(gitStatus.branch) · 变更审阅与 Worktree (⌘⇧D)" : "打开变更审阅与 Worktree 面板 (⌘⇧D)")
                }
                if activeSession != nil && !isFullScreen {
                    Button {
                        isSetupCollapsed.toggle()
                    } label: {
                        Image(systemName: isSetupCollapsed ? "slider.horizontal.below.rectangle" : "chevron.up")
                    }
                    .buttonStyle(.borderless)
                    .help(isSetupCollapsed ? "展开新任务配置栏" : "收起新任务配置栏")
                    .accessibilityLabel(isSetupCollapsed ? "展开新任务配置栏" : "收起新任务配置栏")
                }
                if let session = activeSession, session.isRunning, session.chat == nil {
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
            .frame(height: 42)
            .background(palette.color("base"))
            .overlay(alignment: .bottom) { Divider() }

            ProjectSessionTabs(items: model.tabLayout.tabs.map { tab in
                let session = model.terminalSessions.first { $0.id == tab.id }
                let matched = session == nil ? tab.resolve(model.navigatorRows) : nil
                let hint = session != nil ? "" : tab.sshHost != nil ? "重新连接 · " : model.restoringTabID == tab.id ? "核对中 · " : "待恢复 · "
                return ProjectTabItem(id: tab.id, title: session?.title ?? tab.title ?? matched?.title ?? "\(tab.client.title) · \(tab.model)",
                                      detail: "\(hint)\(tab.workspaceName) · \(model.profileName(for: tab))",
                                      running: session?.isRunning == true)
            }, selected: model.tabLayout.selected, palette: palette,
               select: model.selectTab, close: model.closeTab,
               move: model.moveTerminal,
               rename: { id in renameTarget = model.terminalSessions.first { $0.id == id && $0.sshHost == nil } })
                .frame(height: model.tabLayout.tabs.isEmpty ? 0 : 48)
                .background(palette.color("mantle"))
                .overlay(alignment: .bottom) { Divider() }

            if let session = model.selectedTerminal, let chat = session.chat {
                ChatTerminalTransfer(model: model, session: session, chat: chat).id(session.id)
            } else if let session = model.selectedTerminal, session.sshHost == nil, session.client != .agy,
                      model.conversationTabs.contains(session.id) || session.isRunning {
                HStack {
                    if model.conversationTabs.contains(session.id) {
                        Text(model.activity(session).label(running: session.isRunning)).foregroundStyle(.secondary)
                        Spacer()
                        if session.isRunning {
                            let open = model.interactiveTabs.contains(session.id)
                            Button {
                                model.showInteraction(!open, for: session)
                                if !open { DispatchQueue.main.async { session.control.focus() } }
                            } label: {
                                Label(open ? "收起终端" : "终端交互", systemImage: "terminal")
                            }
                            .help("在对话下方使用原终端确认、拒绝或输入命令")
                        }
                    } else {
                        Spacer()
                        CurrentSessionReasoning(model: model, session: session).id(session.id)
                    }
                }
                .font(.caption)
                .padding(.horizontal, 14).padding(.vertical, 5).background(palette.color("mantle"))
            }

            GeometryReader { geometry in
                let height = min(geometry.size.height * 0.60, 380)
                ZStack(alignment: .bottom) {
                    if isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "terminal")
                                .font(.system(size: 28, weight: .light))
                                .foregroundStyle(Color(nsColor: NSColor(hex: style.effectiveSettings(for: palette).foreground)).opacity(0.58))
                            Text(model.tabLayout.tabs.isEmpty ? "准备运行" : "上次打开的 \(model.tabLayout.tabs.count) 个标签")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(Color(nsColor: NSColor(hex: style.effectiveSettings(for: palette).foreground)))
                            Text(model.tabLayout.tabs.isEmpty ? "选择模型和项目目录，然后启动一个 Agent 任务。" :
                                 "点标签接续已保存的对话。不会自动启动进程，也不会重新发送消息。")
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
                        let interacting = model.interactiveTabs.contains(session.id)
                        TerminalSessionPane(session: session, style: style,
                                            isSelected: model.selectedTerminalID == session.id && (interacting || !model.conversationTabs.contains(session.id)),
                                            interacting: interacting,
                                            onExit: { [weak model, weak session] code in
                                                if let session { model?.processDidExit(sessionID: session.id, exitCode: code) }
                                            })
                            .frame(height: interacting ? height : geometry.size.height)
                    }
                    ForEach(model.terminalSessions.filter { $0.chat != nil }) { session in
                        if let chat = session.chat {
                            let visible = model.selectedTerminalID == session.id
                            ChatPane(chat: chat, client: session.client, model: session.model, workspace: session.workspace)
                                .id(session.id)
                                .opacity(visible ? 1 : 0)
                                .allowsHitTesting(visible)
                                .accessibilityHidden(!visible)
                        }
                    }
                    ForEach(model.terminalSessions.filter {
                        $0.chat == nil && (model.conversationTabs.contains($0.id) || mountedConversations.contains($0.id))
                    }) { session in
                        let visible = model.selectedTerminalID == session.id && model.conversationTabs.contains(session.id)
                        TerminalConversationPane(model: model, session: session, conversation: session.conversation)
                            .id(session.id)
                            .padding(.bottom, model.interactiveTabs.contains(session.id) ? height : 0)
                            .opacity(visible ? 1 : 0)
                            .allowsHitTesting(visible)
                            .accessibilityHidden(!visible)
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
            }
            .onChange(of: model.conversationTabs, initial: true) { _, tabs in
                mountedConversations.formUnion(tabs)
            }
            .onChange(of: model.terminalSessions.map(\.id)) { _, liveIDs in
                mountedConversations.formIntersection(Set(liveIDs))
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

    @ViewBuilder
    private func routeStatusPill(session: TerminalSession, route: RouteConfig) -> some View {
        let activeEvent = model.routeRuntimeStatus.active[route.id]
        let pinnedNodeID = model.routeRuntimeStatus.pins[route.id]
        let cooldowns = model.routeRuntimeStatus.cooldowns[route.id] ?? [:]
        let failedOver = !(activeEvent?.failovers.isEmpty ?? true)
        let pillColor = failedOver ? palette.color("peach") : palette.color("green")
        let label: String = {
            if let ev = activeEvent {
                if let firstHop = ev.failovers.first {
                    return "\(firstHop.profile_name)(\(firstHop.reason)) ↪ \(ev.profile_name)"
                }
                return "\(ev.profile_name) · \(session.model)"
            }
            return "路由 · \(route.name)"
        }()
        Button {
            routePopoverSessionID = routePopoverSessionID == session.id ? nil : session.id
            Task { await model.refreshRouteRuntimeStatus(routeID: route.id) }
        } label: {
            HStack(spacing: 5) {
                Circle().fill(pillColor).frame(width: 6, height: 6)
                Text(label).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(failedOver ? palette.color("peach") : .secondary)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(pillColor.opacity(failedOver ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(pillColor.opacity(0.35), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help("点击查看实时路由状态或运行中热切换上游（无需重启终端）")
        .popover(isPresented: Binding(
            get: { routePopoverSessionID == session.id },
            set: { if !$0 { routePopoverSessionID = nil } }
        )) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(route.name).font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    Button("编辑积木…") {
                        routePopoverSessionID = nil
                        model.openRouteComposer(editing: route.id)
                    }.buttonStyle(.borderless).font(.caption)
                }
                Text("点击任意上游即可在运行中热切换，下一轮请求立即生效，不中断当前终端。")
                    .font(.caption2).foregroundStyle(.secondary)
                Divider()
                ForEach(route.rules.flatMap(\.nodes)) { node in
                    let pname = model.profiles.first { $0.id == node.profile_id }?.name ?? node.profile_id
                    let isPinned = pinnedNodeID == node.id
                    let isActive = activeEvent?.node_id == node.id
                    let cd = cooldowns[node.id]
                    HStack(spacing: 8) {
                        Circle()
                            .fill(cd != nil ? palette.color("peach") : (isActive || isPinned ? palette.color("green") : palette.color("overlay0")))
                            .frame(width: 7, height: 7)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(pname).font(.system(size: 12, weight: isPinned || isActive ? .semibold : .regular))
                            if let cd {
                                Text("冷却中 \(RouteSimulator.formatDuration(cd.remaining_sec))（\(cd.reason)）")
                                    .font(.caption2).foregroundStyle(palette.color("peach"))
                            } else if isPinned {
                                Text("已手动锁定此上游").font(.caption2).foregroundStyle(palette.color("accent"))
                            } else if isActive, let ttfb = activeEvent?.ttfb_ms {
                                Text("当前命中 · TTFB \(ttfb)ms").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button(isPinned ? "取消锁定" : "热切到此") {
                            Task { await model.pinRouteUpstream(routeID: route.id, nodeID: isPinned ? nil : node.id) }
                        }
                        .buttonStyle(.bordered).controlSize(.mini)
                    }
                }
                if !cooldowns.isEmpty || pinnedNodeID != nil {
                    Divider()
                    HStack {
                        if pinnedNodeID != nil {
                            Button("恢复自动优先") { Task { await model.pinRouteUpstream(routeID: route.id, nodeID: nil) } }
                                .buttonStyle(.borderless).font(.caption)
                        }
                        Spacer()
                        if !cooldowns.isEmpty {
                            Button("清除冷却") { Task { await model.resetRouteCooldowns(routeID: route.id) } }
                                .buttonStyle(.borderless).font(.caption)
                        }
                    }
                }
            }
            .padding(12)
            .frame(width: 300)
        }
    }
}

struct ResumeCommandButton: View {
    @ObservedObject var model: ManagerModel
    var session: TerminalSession?
    var history: LocalHistoryEntry?
    @State private var busy = false
    @State private var feedback: String?

    var body: some View {
        Button {
            busy = true
            Task {
                defer { busy = false }
                do {
                    let live = try await model.copyResumeCommand(session: session, history: history)
                    feedback = live ? "命令已复制。粘贴到本机终端即可连接，使用期间请保留原标签。" :
                        "命令已复制。若原会话仍在运行，请等本轮结束并关闭原标签，再到本机终端粘贴执行。"
                } catch { feedback = error.localizedDescription }
            }
        } label: {
            if session != nil {
                Label("复制接续命令", systemImage: "doc.on.doc").font(.caption)
            } else {
                Label("复制接续命令", systemImage: "doc.on.doc").labelStyle(.iconOnly)
            }
        }
        .buttonStyle(.borderless)
        .help("复制接续命令 · 在本机其他终端打开这条 Codex 对话")
        .disabled(busy)
        .popover(isPresented: Binding(get: { feedback != nil }, set: { if !$0 { feedback = nil } })) {
            Text(feedback ?? "").font(.callout).frame(width: 248, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true).padding(14)
        }
    }
}

private struct ChatTerminalTransfer: View {
    @ObservedObject var model: ManagerModel
    let session: TerminalSession
    @ObservedObject var chat: ChatSession
    @State private var confirming = false
    @State private var turn = ""
    @State private var error: String?

    var body: some View {
        let checking = model.checkingTerminal.contains(session.id)
        HStack(spacing: 10) {
            Label("对话", systemImage: "bubble.left")
            Spacer()
            if let reason = chat.terminalBlocker {
                Text(reason).foregroundStyle(.secondary).lineLimit(1)
            }
            Button {
                turn = chat.snapshot.finished_turn_id ?? ""
                confirming = true
            } label: {
                Label(checking ? "正在核对…" : "转到终端", systemImage: "terminal")
            }
            .disabled(checking || chat.terminalBlocker != nil)
        }
        .font(.caption).controlSize(.small)
        .padding(.horizontal, 14).padding(.vertical, 5)
        .alert("在终端接续这条对话？", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("转到终端") {
                Task {
                    do { try await model.transferToTerminal(session, turn: turn) }
                    catch { self.error = error.localizedDescription }
                }
            }
        } message: {
            Text("核对历史后会结束图形进程，在当前标签用原配置恢复同一条对话。已保存的消息会保留，临时进程状态会结束。之后点「对话」即可切回图形视图。")
        }
        .alert("暂时无法转到终端", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(error ?? "") }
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
    let interacting: Bool
    let onExit: (Int32?) -> Void

    var body: some View {
        EmbeddedAgentTerminal(control: session.control, style: style, launch: session.launchSpec,
                              acceptsLocalPaths: session.sshHost == nil, onExit: onExit)
            .id(session.id)
            .opacity(isSelected ? 1 : 0)
            .allowsHitTesting(isSelected)
            .accessibilityHidden(!isSelected)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: isSelected, initial: true) { _, selected in
                if selected && !interacting { DispatchQueue.main.async { session.control.focus() } }
            }
            .onChange(of: interacting) { _, split in
                if isSelected && !split { DispatchQueue.main.async { session.control.focus() } }
            }
    }
}
