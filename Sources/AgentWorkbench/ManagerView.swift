import AppKit
import SwiftUI

struct ManagerView: View {
    @ObservedObject var model: ManagerModel
    @ObservedObject var updates: WorkbenchUpdates
    @Environment(\.workbenchPalette) private var palette
    @State private var isAddProfilePresented = false
    @State private var profilePendingDeletion: KeyProfile?
    @State private var isProfileDeleteConfirmationPresented = false
    @State private var isTerminalFullScreen = false
    @State private var isTaskSetupVisible = true
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var isUsagePresented = false
    @State private var showSSHConnection = false

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 224, max: 260)
                .background(palette.color("mantle"))
        } detail: {
            detail
        }
        .task {
            if model.profiles.isEmpty && !model.isLoading {
                await model.load()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            guard isTerminalFullScreen else { return }
            isTerminalFullScreen = false
            columnVisibility = .all
        }
        .task(id: model.visibleTranscript) {
            await model.followVisibleTranscript()
        }
        .task {
            while !Task.isCancelled {
                await model.refreshActivities()
                let readingTerminal = model.viewingConversation && model.selectedTerminal?.chat == nil
                do { try await Task.sleep(for: .seconds(readingTerminal ? 1 : 3)) } catch { return }
            }
        }
        .onChange(of: model.terminalSessions.count) { oldValue, newValue in
            if newValue > oldValue {
                isTaskSetupVisible = false
            } else if newValue == 0 {
                isTaskSetupVisible = true
            }
        }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                await model.refreshUsage()
                await model.refreshGatewayUsage()
            }
        }
        .sheet(isPresented: $isAddProfilePresented) {
            AddProfileSheet(model: model, official: model.usesOfficialCodex)
        }
        .onChange(of: model.launchScope) { _, current in
            if current == .official {
                Task { await model.manageOfficialCodex(.status) }
            } else if current == .workbench && model.models.isEmpty && model.selectedProfile != nil && !model.isLoadingModels {
                Task { await model.loadModels(for: model.selectedProfileID) }
            }
        }
        .sheet(isPresented: $updates.show) {
            WorkbenchUpdateSheet(updates: updates, manager: model)
        }
        .sheet(isPresented: $model.isModelPickerPresented) {
            ModelPickerSheet(model: model)
        }
        .sheet(isPresented: $model.isGatewaySettingsPresented) {
            GatewaySettingsSheet(model: model)
        }
        .sheet(isPresented: $model.isTerminalAppearancePresented) {
            TerminalAppearanceSheet(model: model)
        }
        .sheet(isPresented: $model.isBillingSettingsPresented) {
            BillingSettingsSheet(model: model)
        }
        .sheet(isPresented: $showSSHConnection) { SSHConnectionSheet(model: model) }
        .sheet(isPresented: $model.isHistoryPresented) {
            HistoryPickerSheet(model: model)
        }
        .sheet(isPresented: $model.isAgentPermissionsPresented) {
            AgentPermissionsSheet(model: model)
        }
        .sheet(isPresented: $model.isToolsPresented) { ToolBridgeSheet(model: model) }
        .confirmationDialog("从历史创建分支？", isPresented: $model.isRestoreConfirmationPresented,
                            titleVisibility: .visible) {
            Button("创建分支并启动") { model.launchConfirmed() }
            Button("取消", role: .cancel) {}
        } message: {
            if let history = model.selectedHistory {
                Text("对话：\(history.title)\n调用配置：\(model.selectedProfile?.name ?? "")\n模型：\(model.selectedModel)\n网关：\(model.gateway)\n\n新分支使用这套配置，保留原对话。历史上下文会发送到该网关，可能产生费用。")
            }
        }
        .confirmationDialog("删除本机调用配置？", isPresented: $isProfileDeleteConfirmationPresented,
                            titleVisibility: .visible) {
            if let profile = profilePendingDeletion {
                Button("删除「\(profile.name)」", role: .destructive) {
                    Task { await model.deleteProfile(profile) }
                    profilePendingDeletion = nil
                }
            }
            Button("取消", role: .cancel) { profilePendingDeletion = nil }
        } message: {
            if let profile = profilePendingDeletion {
                let active = model.terminalSessions.filter { $0.isRunning && $0.profileID == profile.id }.count
                Text("将删除这把 Key 和该配置的只读账单 Token，不会删除历史对话。\(active > 0 ? "已有 \(active) 个运行中的终端仍可能持有 Key。" : "")")
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "terminal")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 2) {
                    #if WORKBENCH_LOCAL_UPDATE_TEST
                    Text("工作台更新测试")
                        .font(.system(size: 13, weight: .semibold))
                    Text("独立配置 · \(updates.current)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    #else
                    Text("Agent 工作台")
                        .font(.system(size: 13, weight: .semibold))
                    Text("终端工作区")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    #endif
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 20)
            Button { updates.open() } label: {
                Label(updates.nextVersion.map { "新版 \($0)" } ?? "更新与客户端",
                      systemImage: updates.nextVersion == nil ? "arrow.triangle.2.circlepath" : "arrow.down.circle")
            }
            .buttonStyle(.borderless)
            .help("当前版本 \(updates.current) · 查看更新说明、安装或更新客户端")
            .padding(.horizontal, 16)
            .padding(.bottom, 14)

            Button {
                isTaskSetupVisible = true
                Task { await model.showGlobalHistory() }
            } label: {
                Label("恢复最近对话", systemImage: "clock.arrow.circlepath")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 16)
            .padding(.bottom, 14)

            Button { showSSHConnection = true } label: {
                Label("手机连接", systemImage: "iphone")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 16)
            .padding(.bottom, 14)

            if !model.terminalSessions.isEmpty {
                RunningSessionsList(model: model) { id in
                    isTaskSetupVisible = false
                    model.selectTerminal(id)
                }
                Divider().padding(.vertical, 10)
            }

            HStack {
                Text("调用配置")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                #if !WORKBENCH_LOCAL_UPDATE_TEST
                Button {
                    isAddProfilePresented = true
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .disabled(model.usesSystemCLI)
                .help("添加 API 网关配置或登录 Codex 官方账号")
                #endif
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)

            if model.isLoading {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.usesOfficialCodex {
                Button {
                    isAddProfilePresented = true
                } label: {
                    Label("Codex 官方账号", systemImage: "person.crop.circle")
                }
                .buttonStyle(.borderless)
                Text(model.officialStatus.label).font(.caption).foregroundStyle(.secondary)
                Spacer()
            } else if model.profiles.isEmpty {
                #if WORKBENCH_LOCAL_UPDATE_TEST
                ContentUnavailableView {
                    Label("测试配置", systemImage: "key")
                } description: {
                    Text("已保存的 Key 请在桌面上的正式工作台查看。")
                }
                .padding(12)
                #else
                ContentUnavailableView {
                    Label("添加配置", systemImage: "key")
                } description: {
                    Text("添加 API 网关或登录 Codex 官方账号")
                } actions: {
                    VStack(spacing: 8) {
                        Button("安装客户端") { updates.open() }
                        Button("添加配置") { isAddProfilePresented = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
                .padding(12)
                #endif
                Spacer()
            } else {
                List(selection: Binding(
                    get: { model.selectedProfileID.isEmpty ? nil : model.selectedProfileID },
                    set: { value in
                        guard let value, let profile = model.profiles.first(where: { $0.id == value }) else { return }
                        Task { await model.selectProfile(profile) }
                    }
                )) {
                    ForEach(model.profiles) { profile in
                        HStack(spacing: 4) {
                            Label {
                                Text(profile.name)
                                    .lineLimit(1)
                            } icon: {
                                Image(systemName: "key.horizontal.fill")
                                    .foregroundStyle(profile.id == model.selectedProfileID ? Color.accentColor : Color.secondary)
                            }
                            Spacer(minLength: 2)
                            if profile.id != "free" {
                                Button(role: .destructive) {
                                    profilePendingDeletion = profile
                                    isProfileDeleteConfirmationPresented = true
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 10))
                                        .frame(width: 22, height: 22)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .disabled(model.isDeletingProfile)
                                .help("删除本机 Key 配置")
                            }
                        }
                        .tag(profile.id)
                        .help(profile.name)
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .disabled(model.usesSystemCLI)
            }

            Button {
                model.isAgentPermissionsPresented = true
            } label: {
                Label("权限设置", systemImage: "hand.raised")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Button { model.isToolsPresented = true } label: {
                Label("工具与插件", systemImage: "puzzlepiece.extension")
            }.buttonStyle(.borderless).padding(.horizontal, 16).padding(.vertical, 6)

            AppearancePicker().padding(.horizontal, 16).padding(.vertical, 12)

            Spacer(minLength: 12)
            Divider().opacity(0.35)
            if !model.usesOfficialCodex {
                HStack(spacing: 8) {
                    Circle()
                        .fill(model.isStatusError ? Color.orange : Color.accentColor)
                        .frame(width: 6, height: 6)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("本机网关")
                            .font(.system(size: 10, weight: .medium))
                        Text(URL(string: model.gateway)?.host ?? "127.0.0.1")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button {
                        model.showGatewaySettings()
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .buttonStyle(.borderless)
                    .help("设置本机或远程网关地址")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
    }

    private var detail: some View {
        VStack(spacing: 0) {
            if !isTerminalFullScreen {
                if !model.terminalSessions.isEmpty && !isTaskSetupVisible {
                    taskContextBar
                } else {
                    configuration
                }
                Divider()
            }
            TerminalPanel(model: model, style: model.terminalStyle,
                          isFullScreen: isTerminalFullScreen,
                          onToggleFullScreen: toggleTerminalFullScreen,
                          isEmpty: model.terminalSessions.isEmpty,
                          onChooseWorkspace: model.chooseWorkspace)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !isTerminalFullScreen {
                statusBar
            }
        }
        .background(palette.color("base"))
    }

    private func toggleTerminalFullScreen() {
        let entering = !isTerminalFullScreen
        isTerminalFullScreen = entering
        columnVisibility = entering ? .detailOnly : .all
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard let window = NSApp.keyWindow else { return }
            let isWindowFullScreen = window.styleMask.contains(.fullScreen)
            if entering != isWindowFullScreen {
                window.toggleFullScreen(nil)
            }
        }
    }

    private var taskContextBar: some View {
        HStack(spacing: 12) {
            Image(systemName: model.viewingConversation ? "bubble.left.and.bubble.right.fill" : "terminal.fill")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.viewingConversation ? "图形对话" : "当前终端")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("\(model.selectedTerminal?.client.title ?? "Agent") · \(model.selectedTerminal?.model ?? "") · \(model.selectedTerminal?.workspaceName ?? "") · \(model.runningSessionCount) 个运行中")
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(model.selectedTerminal?.permissions ?? "")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                isTaskSetupVisible = true
            } label: {
                Label("配置任务", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(.borderless)
            .help("展开模型、项目和会话配置")
            if model.supportsChat {
                chatButton.controlSize(.small)
            } else {
                Button {
                    model.requestLaunch()
                } label: {
                    Label("新建任务", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!model.canLaunch)
                .help(model.usesSystemCLI ? "使用所选客户端的系统配置新增终端" : "使用当前工作台配置新增一个独立终端")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(palette.color("mantle"))
    }

    @State private var reasoningPresented = false
    private var chatButton: some View {
        Button { model.requestLaunch(chat: true) } label: {
            Label("新建图形对话", systemImage: "plus.bubble")
        }
        .buttonStyle(.borderedProminent)
        .disabled(!model.canLaunch)
        .help("在 \(model.workspace) 新建可直接发送、停止和审批的 Codex 对话")
    }

    private var configuration: some View {
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                ForEach(ClientKind.allCases) { client in
                    Button { model.activeClient = client } label: {
                        HarnessIcon(client: client)
                            .frame(width: 32, height: 27)
                            .background(model.activeClient == client ? Color.accentColor.opacity(0.20) : .clear,
                                        in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(client.title)
                    .accessibilityLabel(client.title)
                    .accessibilityAddTraits(model.activeClient == client ? .isSelected : [])
                }
            }

            Picker("启动方式", selection: $model.launchScope) {
                ForEach(model.availableScopes) { scope in Text(scope.title).tag(scope) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .help("工作台配置使用所选 Key 和模型。Codex 官方账号使用独立的 ChatGPT 登录。系统 CLI 沿用终端配置。")

            if model.usesOfficialCodex {
                Button { isAddProfilePresented = true } label: {
                    Label(model.officialAction != nil ? "正在检查账号" :
                            model.officialStatus == .signedIn ? "ChatGPT 已登录" : "登录 ChatGPT",
                          systemImage: "person.crop.circle")
                }.help("管理工作台的 Codex 官方账号。模型在 Codex 内选择。")
            } else if !model.usesSystemCLI {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Button {
                            model.modelSearch = ""
                            model.isModelPickerPresented = true
                        } label: {
                            Label {
                                Text(model.selectedModel.isEmpty ? (model.isLoadingModels ? "正在读取模型" : "选择模型") : model.selectedModel)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            } icon: {
                                Image(systemName: "cpu")
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(model.selectedProfile == nil)
                        Button {
                            Task { await model.loadModels(for: model.selectedProfileID) }
                        } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .disabled(model.selectedProfile == nil || model.isLoadingModels)
                        .help("刷新模型列表")
                        .accessibilityLabel("刷新模型列表")
                    }
                    if !model.modelLoadError.isEmpty {
                        Text(model.isUsingCachedModels ? "刷新失败，保留上次选择" : "模型读取失败，请刷新或切换配置")
                            .font(.system(size: 9)).foregroundStyle(.orange).lineLimit(1)
                            .help(model.modelLoadError)
                    }
                }
                .frame(minWidth: 150, idealWidth: 205, maxWidth: 235)
                .help("\(model.models.count) 个可用模型")
                Button { reasoningPresented.toggle() } label: {
                    Label("思考", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(.bordered)
                .help("启动默认思考强度：\(ReasoningEffort.label(model.selectedReasoningEffort))")
                .popover(isPresented: $reasoningPresented) {
                    VStack(alignment: .leading, spacing: 14) {
                        ReasoningEffortSlider(value: $model.selectedReasoningEffort, label: "启动默认思考强度")
                        Text(model.activeClient == .agy ? "应用于使用当前配置和模型新建或恢复的 Antigravity 会话。" : "按客户端、调用配置和模型分别保存，用于之后启动或恢复。客户端默认不额外指定；当前运行会话请使用终端旁的思考强度入口。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(18).frame(width: 350)
                }
            } else {
                Text("沿用终端配置")
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 150, idealWidth: 205, maxWidth: 235, alignment: .leading)
            }

            Button {
                model.chooseWorkspace()
            } label: {
                Label {
                    Text(model.workspace.isEmpty ? "选择项目目录" : URL(fileURLWithPath: model.workspace).lastPathComponent)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } icon: {
                    Image(systemName: "folder")
                }
            }
            .buttonStyle(.bordered)
            .frame(minWidth: 130, maxWidth: .infinity)
            .help(model.workspace.isEmpty ? "选择 Agent 工作目录" : model.workspace)

            Menu {
                Button("新会话") { model.selectSessionMode(.new) }
                Button("恢复最近对话") { model.selectSessionMode(.continue) }
                Button("选择对话恢复") { Task { await model.showHistory(restore: true) } }
                if model.launchScope == .workbench {
                    Button("从历史创建分支") { model.selectSessionMode(.resume) }
                }
            } label: {
                Label(model.sessionMode.compactTitle, systemImage: "clock.arrow.circlepath")
                    .lineLimit(1)
                    .frame(maxWidth: 145)
            }
            .menuStyle(.borderlessButton)
            .help(model.selectedHistory.map { "分支来源：\($0.title)" } ??
                  "恢复使用对话的原配置，范围为当前项目目录。")

            if model.supportsChat {
                Button { model.requestLaunch() } label: {
                    Image(systemName: "terminal")
                }
                .help("新建 Codex 终端会话")
                .accessibilityLabel("新建终端")
                .disabled(!model.canLaunch)
                chatButton
            } else {
                Button {
                    model.requestLaunch()
                } label: {
                    Label(model.sessionMode == .resume && !model.usesSystemCLI ? "启动分支" : "启动", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canLaunch)
                .keyboardShortcut(model.selectedTerminal?.chat == nil ? KeyboardShortcut(.return, modifiers: .command) : nil)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Image(systemName: model.isStatusError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                .foregroundStyle(model.isStatusError ? Color.orange : Color.accentColor)
                .font(.system(size: 11))
            Text(model.statusMessage)
                .font(.system(size: 10))
                .foregroundStyle(model.isStatusError ? Color.orange : Color.secondary)
                .lineLimit(1)
            Spacer()
            if !model.usesOfficialCodex {
                Button { isUsagePresented.toggle() } label: {
                    Text(model.gatewayAccount?.balanceLabel ?? "网关余额 · 未获取")
                        .font(.system(size: 10)).monospacedDigit().lineLimit(1)
                }
                .buttonStyle(.borderless)
                .help("查看当前配置的账户余额和网关账单")
            }
            Button { isUsagePresented.toggle() } label: {
                Text(!model.usageError.isEmpty ? model.usageError : model.usage.sessions.isEmpty ? "Token · 尚无本地记录" :
                        "历史累计 · 输入 \(usageCount(model.usage.inputTokens)) · 输出 \(usageCount(model.usage.outputTokens)) · \(model.usage.costLabel)")
                    .font(.system(size: 10, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .buttonStyle(.borderless)
            .help("查看隔离会话历史累计；输入已含缓存，推理属于输出细分。")
            .popover(isPresented: $isUsagePresented) {
                UsageDetailsView(model: model)
            }
            Button {
                Task { await model.refreshUsage() }
            } label: {
                Image(systemName: model.isLoadingUsage ? "arrow.triangle.2.circlepath" : "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(model.isLoadingUsage)
            .help("刷新 Token 用量")
            Text(model.usesOfficialCodex ? "官方账号" : (URL(string: model.gateway)?.port.map(String.init) ?? "网关"))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .frame(height: 27)
    }

}

private struct HistoryNode: Identifiable {
    let id: String
    let title: String
    var children: [HistoryNode]? = nil
    var entry: LocalHistoryEntry? = nil

    static func outline(_ entries: [LocalHistoryEntry]) -> [Self] {
        build(entries.map { entry in
            let parts = entry.workspace.isEmpty ? [] : URL(fileURLWithPath: entry.workspace).standardizedFileURL.pathComponents
            return (parts, entry)
        }, prefix: [])
    }

    private static func build(_ rows: [([String], LocalHistoryEntry)], prefix: [String]) -> [Self] {
        var folders: [String: [([String], LocalHistoryEntry)]] = [:]
        var conversations: [Self] = []
        for (parts, entry) in rows {
            if parts.count > prefix.count {
                folders[parts[prefix.count], default: []].append((parts, entry))
            } else {
                conversations.append(Self(id: entry.id, title: entry.title, entry: entry))
            }
        }
        let branches = folders.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.compactMap { folder -> Self? in
            guard let group = folders[folder] else { return nil }
            var path = prefix + [folder]
            // Skip parent directories with neither conversations nor multiple children.
            while let next = group.first?.0.dropFirst(path.count).first,
                  group.allSatisfy({ $0.0.count > path.count && $0.0[path.count] == next }) {
                path.append(next)
            }
            return Self(id: "folder:" + NSString.path(withComponents: path),
                        title: NSString.path(withComponents: Array(path.dropFirst(prefix.count))),
                        children: build(group, prefix: path))
        }
        return branches + conversations
    }
}

private struct HistoryPickerSheet: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var showArchived = false

    @State private var clientFilter: String
    init(model: ManagerModel) {
        self.model = model
        _clientFilter = State(initialValue: model.activeClient.rawValue)
    }

    private var filtered: [LocalHistoryEntry] {
        return model.historySessions.filter {
            $0.isArchived == showArchived && (clientFilter == "all" || $0.client == clientFilter) && (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)
                || ($0.preview?.localizedCaseInsensitiveContains(query) ?? false)
                || ($0.project_path?.localizedCaseInsensitiveContains(query) ?? false)
                || $0.workspace.localizedCaseInsensitiveContains(query)
                || $0.profile_name.localizedCaseInsensitiveContains(query)
                || $0.model.localizedCaseInsensitiveContains(query))
        }
    }

    @State private var byDirectory = false
    @State private var showArchivedProjects = false
    @State private var projectToDelete: HistoryProject?
    @State private var byProject = false
    @State private var renameEntry: LocalHistoryEntry?
    @State private var renameDraft = ""
    @State private var showNewProject = false
    @State private var newProjectName = ""
    @State private var newProjectParent = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.historyScope == "global" ? "恢复最近对话" : model.historyScope == "restoreWorkspace" ? "恢复当前目录的对话" : "从当前项目的历史创建分支").font(.headline)
                    Text(model.historyScope == "global"
                         ? "从所有项目中选一条对话，点击即用原配置恢复。"
                         : model.historyScope == "restoreWorkspace" ? "当前目录 · \(model.workspace) · 点击用原配置恢复。"
                         : "只列出「\(URL(fileURLWithPath: model.workspace).lastPathComponent)」中的对话。分支使用当前选择的调用配置与模型。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)
            if model.historyScope == "global" {
                Picker("客户端", selection: $clientFilter) {
                    ForEach(ClientKind.allCases) { client in Text(client.title).tag(client.rawValue) }
                    Text("全部客户端").tag("all")
                }.pickerStyle(.segmented).padding(.horizontal, 16).padding(.bottom, 10)
            }
            Picker("归档状态", selection: $showArchived) {
                Text("未归档").tag(false)
                Text("已归档").tag(true)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
            if model.historyScope == "global" {
                Picker("浏览方式", selection: $byDirectory) {
                    Text("最近").tag(false)
                    Text("按目录").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            }
            HStack {
                Picker("整理方式", selection: $byProject) {
                    Text("全部对话").tag(false)
                    Text("按项目").tag(true)
                }
                .pickerStyle(.segmented)
                Button { showNewProject = true } label: { Label("新建项目", systemImage: "folder.badge.plus") }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
            if byProject {
                Picker("项目状态", selection: $showArchivedProjects) {
                    Text("活跃项目").tag(false)
                    Text("已归档项目").tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
            }
            TextField("搜索标题、项目或配置", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            if !model.isLoadingHistory && !model.historyWarning.isEmpty {
                Text(model.historyWarning).font(.caption).foregroundStyle(.orange)
            }
            if model.isLoadingHistory {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !model.historyError.isEmpty {
                ContentUnavailableView("读取历史失败", systemImage: "exclamationmark.circle",
                                      description: Text(model.historyError))
            } else if filtered.isEmpty && !byProject {
                ContentUnavailableView("没有找到本地历史", systemImage: "clock.arrow.circlepath",
                                      description: Text("当前客户端和筛选条件下没有匹配的对话。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if byProject {
                        let groups = groupedSessions
                        let projects = visibleProjects(in: groups)
                        ForEach(projects) { project in
                            Section {
                                ForEach(groups[project.id] ?? []) { entry in conversation(entry) }
                            } header: {
                                HStack {
                                    Text(project.path)
                                    Spacer()
                                    if project.parent_archived {
                                        Text("随父项目归档").foregroundStyle(.secondary)
                                    } else {
                                        Button(project.archived ? "取消项目归档" : "归档项目") {
                                            Task { await model.setHistoryProjectArchived(project, archived: !project.archived) }
                                        }
                                        .buttonStyle(.borderless)
                                        if project.archived && !model.historyProjects.contains(where: { $0.parent_id == project.id }) {
                                            Button("删除分类", role: .destructive) { projectToDelete = project }
                                                .buttonStyle(.borderless)
                                        }
                                    }
                                }
                            }
                        }
                        if !showArchivedProjects, let entries = groups[""] {
                            Section("未分类") { ForEach(entries) { entry in conversation(entry) } }
                        }
                        if projects.isEmpty && (showArchivedProjects || groups[""] == nil) {
                            Text(showArchivedProjects ? "没有已归档项目" : "没有符合条件的项目").foregroundStyle(.secondary)
                        }
                    } else if byDirectory {
                        OutlineGroup(HistoryNode.outline(filtered), children: \.children) { node in
                            if let entry = node.entry {
                                conversation(entry)
                            } else {
                                Label(node.title, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                            }
                        }
                    } else {
                        ForEach(filtered) { entry in conversation(entry) }
                    }
                }
                .listStyle(.inset)
            }
        }
        .frame(minWidth: 620, minHeight: 440)
        .alert("删除项目分类？", isPresented: Binding(get: { projectToDelete != nil }, set: { if !$0 { projectToDelete = nil } }), presenting: projectToDelete) { project in
            Button("取消", role: .cancel) {}
            Button("删除分类", role: .destructive) {
                Task { await model.deleteHistoryProject(project) }
            }
        } message: { project in
            Text("“\(project.path)”中的对话将归入“未分类”，仍可从历史列表恢复。")
        }
        .alert("重命名会话", isPresented: Binding(get: { renameEntry != nil }, set: { if !$0 { renameEntry = nil } })) {
            TextField("会话名称", text: $renameDraft)
            Button("取消", role: .cancel) { renameEntry = nil }
            Button("保存") {
                if let entry = renameEntry { Task { await model.renameHistory(entry, title: renameDraft); renameEntry = nil } }
            }
        }
        .alert("新建项目", isPresented: $showNewProject) {
            TextField("项目名称", text: $newProjectName)
            Picker("父项目", selection: $newProjectParent) {
                Text("无（顶层项目）").tag("")
                ForEach(activeProjects) { project in Text(project.path).tag(project.id) }
            }
            Button("取消", role: .cancel) { newProjectName = "" }
            Button("创建") {
                let name = newProjectName; let parent = newProjectParent.isEmpty ? nil : newProjectParent
                newProjectName = ""; newProjectParent = ""
                Task { await model.createHistoryProject(name: name, parentID: parent) }
            }
        }
    }

    private var activeProjects: [HistoryProject] { model.historyProjects.filter { !$0.archived } }

    private var groupedSessions: [String: [LocalHistoryEntry]] {
        Dictionary(grouping: filtered) { $0.project_id ?? "" }
    }

    private func visibleProjects(in groups: [String: [LocalHistoryEntry]]) -> [HistoryProject] {
        return model.historyProjects.filter { project in
            project.archived == showArchivedProjects && (groups[project.id] != nil ||
                (model.historyScope == "global" && (query.isEmpty || project.path.localizedCaseInsensitiveContains(query))))
        }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    private func conversation(_ entry: LocalHistoryEntry) -> some View {
        HStack(spacing: 12) {
        Button {
            model.chooseHistory(entry)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Image(systemName: entry.client == "codex" ? "terminal.fill" : "bubble.left.and.bubble.right.fill")
                        .foregroundStyle(.secondary)
                    Text(entry.title.isEmpty ? "未命名会话" : entry.title)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Spacer()
                    Text(entry.updatedDate, style: .relative)
                        .font(.caption2).foregroundStyle(.tertiary)
                }
                Text("\(entry.clientKind.title) · \(entry.model.isEmpty ? "模型未知" : entry.model) · \(entry.isGlobal ? "系统 CLI" : (entry.profile_name.isEmpty ? "来源配置未知" : entry.profile_name))")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let preview = entry.preview, !preview.isEmpty {
                    Text(preview).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Text(entry.workspace.isEmpty ? "项目目录未知" : entry.workspace)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                if let project = entry.project_path, !project.isEmpty {
                    Text("项目：\(project)").font(.caption2).foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        Button(entry.isArchived ? "取消归档" : "归档") {
            Task { await model.archiveHistory(entry, archived: !entry.isArchived) }
        }
        .disabled(!model.archivingHistoryRef.isEmpty)
        .help("只改变历史列表显示；保留对话内容、原配置和正在运行的终端。")
        Menu {
            Button("未分类") { Task { await model.assignHistoryProject(entry, projectID: nil) } }
            ForEach(activeProjects) { project in
                Button(project.path) { Task { await model.assignHistoryProject(entry, projectID: project.id) } }
            }
        } label: { Image(systemName: "folder") }
        .help("整理到项目")
        if entry.clientKind == .codex {
            ResumeCommandButton(model: model, history: entry)
        }
        Button {
            renameDraft = entry.title
            renameEntry = entry
        } label: { Image(systemName: "pencil") }
        .help("重命名会话")
        }
        .padding(.vertical, 4)
    }
}

private struct UsageDetailsView: View {
    @ObservedObject var model: ManagerModel
    @State private var page = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !model.usesOfficialCodex {
                Picker("统计内容", selection: $page) {
                    Text("用量与费用").tag(0)
                    Text("账户账单（可选）").tag(1)
                }.pickerStyle(.segmented)
            }
            if page == 0 || model.usesOfficialCodex { ScrollView { UsageAnalyticsView(model: model) }.frame(maxHeight: 640) }
            else { GatewayBillingPanel(model: model) }
        }.padding(18).frame(width: 620)
    }
}

private struct RunningSessionsList: View {
    @ObservedObject var model: ManagerModel
    let select: (UUID) -> Void
    @Environment(\.workbenchPalette) private var palette
    @State private var onlyAttention = false
    @State private var expanded = true

    var body: some View {
        let pending = model.terminalSessions.filter {
            let item = model.activity($0)
            return $0.isRunning ? item.needsAttention : item.unread
        }
        let rows = onlyAttention ? pending : model.terminalSessions
        VStack(spacing: 6) {
            HStack {
                Button { expanded.toggle() } label: {
                    Label("本机会话", systemImage: expanded ? "chevron.down" : "chevron.right")
                }.buttonStyle(.plain)
                Spacer(minLength: 4)
                Button {
                    onlyAttention.toggle()
                    expanded = true
                } label: {
                    Label("需我处理 \(pending.count)", systemImage: onlyAttention ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(onlyAttention ? palette.color("accent") : palette.color("muted"))
                .help(onlyAttention ? "显示全部本机会话" : "只看有新回复的会话")
            }
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 12)
            if expanded {
                if rows.isEmpty {
                    Text("暂无待处理会话").font(.caption).foregroundStyle(.secondary).padding(.vertical, 6)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(rows) { session in
                                    row(session).id(session.id)
                                }
                            }
                        }
                        .frame(height: CGFloat(min(3, rows.count) * 58))
                        .onChange(of: model.selectedTerminalID, initial: true) { _, id in
                            if let id { proxy.scrollTo(id) }
                        }
                    }
                }
            }
        }
    }

    private func row(_ session: TerminalSession) -> some View {
        let item = model.activity(session)
        let selected = model.selectedTerminalID == session.id
        return Button { select(session.id) } label: {
            HStack(spacing: 7) {
                HarnessIcon(client: session.client).accessibilityLabel(session.client.title)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(session.customTitle ?? session.workspaceName).font(.system(size: 12, weight: .medium))
                        Spacer(minLength: 0)
                        if item.unread {
                            Image(systemName: "circle.fill").font(.system(size: 7))
                                .foregroundStyle(palette.color("accent")).accessibilityLabel("新回复")
                        }
                        Text(item.lastActivity ?? session.openedAt, style: .time).monospacedDigit().foregroundStyle(.secondary)
                    }
                    Text(session.customTitle == nil ? session.title : session.workspaceName + " · " + session.profileName)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 5) {
                        Text(item.label(running: session.isRunning))
                            .foregroundStyle(item.needsAttention ? palette.color("accent") : palette.color("muted"))
                        if session.isRunning {
                            Text(item.remote ? "移动端控制" : "本机控制").foregroundStyle(.secondary)
                        }
                    }
                }.font(.system(size: 10)).lineLimit(1)
            }
            .padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: 56)
            .background(selected ? palette.color("accent").opacity(0.13) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .help("\(session.title)\n\(session.workspace)\n\(session.profileName)")
    }
}

struct HarnessIcon: View {
    let client: ClientKind
    var body: some View {
        if let url = Bundle.main.url(forResource: client.rawValue, withExtension: "pdf", subdirectory: "Harness"),
           let image = NSImage(contentsOf: url) {
            Image(nsImage: image)
                .renderingMode(client == .agy ? .original : .template)
                .resizable().scaledToFit().frame(width: 18, height: 18)
        } else {
            Text(String(client.title.prefix(1))).font(.headline)
        }
    }
}

private struct ModelPickerSheet: View {
    @State private var manualModel = ""
    @ObservedObject var model: ManagerModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("选择 \(model.activeClient.title) 模型")
                        .font(.system(size: 18, weight: .semibold))
                    Text("\(model.models.count) 个模型 · \(model.selectedProfile?.name ?? "") · 能力标签按名称推断")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await model.loadModels(for: model.selectedProfileID) }
                } label: {
                    Label(model.isLoadingModels ? "正在刷新" : "刷新模型列表", systemImage: "arrow.clockwise")
                }
                .disabled(model.isLoadingModels || model.selectedProfile == nil)
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(18)

            if !model.modelLoadError.isEmpty {
                Text(model.modelLoadError + (model.isUsingCachedModels ? "\n已保留上次模型选择，仍可尝试启动；实际连接情况由终端报告。" : "\n可手动填写模型 ID；实际可用性由客户端请求确认。"))
                    .font(.system(size: 11)).foregroundStyle(.orange)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18).padding(.bottom, 8)
            }

            HStack {
                TextField("手动填写模型 ID", text: $manualModel)
                    .textFieldStyle(.roundedBorder)
                Button("使用此 ID") {
                    model.selectedModel = manualModel.trimmingCharacters(in: .whitespacesAndNewlines)
                    dismiss()
                }
                .disabled(manualModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || manualModel.count > 250 || manualModel.contains(where: { $0.isNewline || $0 == "\0" }))
            }.padding(.horizontal, 18).padding(.bottom, 10)
            if model.activeClient == .agy {
                Picker("此配置的 Antigravity 网关协议", selection: $model.agyProtocol) {
                    Text("OpenAI Chat Completions").tag("openai")
                    Text("Gemini GenerateContent").tag("genai")
                }.padding(.horizontal, 18)
                Text("网关需接受 Bearer Key。API 地址填写到版本或代理前缀，例如 /v1 或 /v1beta。")
                    .font(.caption).foregroundStyle(.secondary).padding(.bottom, 10)
            } else {
                Text("Claude 需要 Anthropic Messages，Codex 需要 OpenAI Responses；只支持 Chat Completions 的网关不能直接供 Codex 使用。")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .padding(.horizontal, 18).padding(.bottom, 10)
            }
            TextField("搜索模型名称", text: $model.modelSearch)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 18)
                .padding(.bottom, 10)

            Picker("筛选", selection: $model.modelFilter) {
                ForEach(ModelFilter.allCases) { filter in
                    Text(filter.title).tag(filter)
                }
            }
            .pickerStyle(.menu)
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
            Text("编程、视觉和图像候选仅按模型 ID 名称推断；上游未提供能力字段时，不能据此确认工具调用或图像能力。")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 18)
                .padding(.bottom, 8)

            List(model.filteredModels, id: \.self) { item in
                HStack {
                    Button {
                        model.selectedModel = item
                        dismiss()
                    } label: {
                        HStack(spacing: 8) {
                            Text(item)
                                .font(.system(size: 12, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                            if item == model.selectedModel {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Spacer()
                    Button {
                        model.toggleFavorite(item)
                    } label: {
                        Image(systemName: model.isFavorite(item) ? "bookmark.fill" : "bookmark")
                            .font(.system(size: 14, weight: .regular))
                            .foregroundStyle(model.isFavorite(item) ? Color.accentColor : Color.secondary)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(model.isFavorite(item) ? "取消收藏 \(item)" : "收藏 \(item)")
                    .help(model.isFavorite(item) ? "取消收藏" : "收藏模型")
                }
                .listRowInsets(EdgeInsets(top: 2, leading: 10, bottom: 2, trailing: 6))
            }
            .listStyle(.inset)
        }
        .frame(width: 520, height: 620)
        .background(.regularMaterial)
    }
}

private struct GatewaySettingsSheet: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "network")
                    .foregroundStyle(Color.accentColor)
                Text("网关连接")
                    .font(.system(size: 17, weight: .semibold))
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("关闭")
            }
            Text(model.selectedProfile == nil || model.selectedProfile?.id == "free"
                 ? "设置新 Key 使用的默认 API 基础地址（支持自定义路径）。无需使用 CCHP；Claude 需要 Anthropic Messages 兼容接口，Codex 需要 OpenAI Responses，Antigravity 可选 OpenAI Chat Completions 或 Gemini GenerateContent。远程地址必须使用 HTTPS。"
                 : "修改当前 Key 对应的网关 API 基础地址（支持自定义路径）。远程地址必须使用 HTTPS。其他 Key 配置和已运行的终端不会改变。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("调用 API 基础地址（可含路径）").font(.caption).foregroundStyle(.secondary)
            TextField("http://127.0.0.1:8081", text: $model.gatewayDraft)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
            ModelCatalogAddressFields(shared: $model.sharedModelCatalogDraft, url: $model.modelCatalogURLDraft)
            Toggle("保存时读取模型列表", isOn: $model.readModelsOnSave)
            if !model.gatewaySettingsError.isEmpty { Text(model.gatewaySettingsError).font(.caption).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    Task { await model.saveGateway() }
                } label: {
                    if model.isSavingGateway { ProgressView().controlSize(.small) }
                    else { Text(model.selectedProfile == nil || model.selectedProfile?.id == "free" ? "保存为默认网关" : "保存到当前 Key") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.gatewayDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.isSavingGateway || (!model.sharedModelCatalogDraft && model.modelCatalogURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
        .padding(22)
        .frame(width: 520)
    }
}

private struct TerminalAppearanceSheet: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft = TerminalStyleSettings.defaults

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Toggle("终端跟随应用主题", isOn: $draft.followAppearance)
            Text("关闭后使用下方自定义配色；已有颜色会保留。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Image(systemName: "paintbrush.pointed")
                    .foregroundStyle(Color.accentColor)
                Text("共享终端外观")
                    .font(.system(size: 17, weight: .semibold))
                Spacer()
                Menu("配色预设") {
                    ForEach(TerminalThemePreset.all) { preset in
                        Button(preset.title) {
                            draft.followAppearance = false
                            draft.foreground = preset.foreground
                            draft.background = preset.background
                            draft.cursor = preset.cursor
                        }
                    }
                }
            }
            HStack {
                Text("字体")
                    .frame(width: 76, alignment: .leading)
                TextField("SFMono-Regular", text: $draft.fontName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                Stepper("字号 \(Int(draft.fontSize))", value: $draft.fontSize, in: 9...24, step: 1)
                    .frame(width: 150)
            }
            colorRow("文字", value: $draft.foreground)
            colorRow("背景", value: $draft.background)
            colorRow("光标", value: $draft.cursor)
            Stepper("滚动缓冲 \(draft.scrollback) 行", value: $draft.scrollback, in: 500...20_000, step: 500)
            Text("字体和颜色会同步应用到所有打开的 PTY；滚动缓冲对新建终端生效。此配置不含 Key 或会话信息。")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(model.terminalStyle.configURL.path)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
                .lineLimit(2)
            if !model.terminalStyle.errorMessage.isEmpty {
                Text(model.terminalStyle.errorMessage)
                    .font(.system(size: 10))
                    .foregroundStyle(Color.orange)
            }
            HStack {
                Button("打开 JSON") { model.terminalStyle.openConfigFile() }
                Button("重新读取") {
                    if model.terminalStyle.reload() { draft = model.terminalStyle.settings }
                }
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存并应用") {
                    model.terminalStyle.update(draft)
                    if model.terminalStyle.errorMessage.isEmpty { dismiss() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 520)
        .onAppear { draft = model.terminalStyle.settings }
    }

    private func colorRow(_ title: String, value: Binding<String>) -> some View {
        HStack {
            Text(title)
                .frame(width: 76, alignment: .leading)
            Circle()
                .fill(Color(nsColor: NSColor(hex: value.wrappedValue)))
                .frame(width: 16, height: 16)
            TextField("#RRGGBB", text: value)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
                .frame(width: 115)
        }
    }
}

private struct ModelCatalogAddressFields: View {
    @Binding var shared: Bool
    @Binding var url: String

    var body: some View {
        Toggle("模型目录与调用共用地址", isOn: $shared)
        if !shared {
            VStack(alignment: .leading, spacing: 6) {
                Text("模型目录完整 URL").font(.caption).foregroundStyle(.secondary)
                TextField("https://服务商/api/paas/v4/models", text: $url).textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                Text("只向此地址读取模型列表，使用同一把调用 Key；请填写服务商可信地址。推理仍使用调用地址。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct AddProfileSheet: View {
    @ObservedObject var model: ManagerModel
    @State var official: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var key = ""
    @State private var gateway = ""
    @State private var readModels = true
    @State private var sharedCatalog = true
    @State private var catalogURL = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: official ? "person.crop.circle" : "key.horizontal")
                    .font(.system(size: 18))
                    .foregroundStyle(Color.accentColor)
                Text(official ? "Codex 官方账号" : "添加调用配置")
                    .font(.system(size: 17, weight: .semibold))
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("关闭")
                    .disabled(model.officialAction == .login || model.officialAction == .logout)
            }

            Picker("配置类型", selection: $official) {
                Text("API 网关").tag(false)
                Text("官方账号").tag(true)
            }.labelsHidden().pickerStyle(.segmented)
                .disabled(model.isAddingProfile || model.officialAction != nil)
            if official {
                OfficialAccountSettings(model: model)
            } else {
                gatewayFields
            }
        }
        .onAppear {
            if gateway.isEmpty { gateway = model.gateway }
        }
        .padding(22)
        .frame(width: 440)
        .background(.regularMaterial)
        .interactiveDismissDisabled(model.officialAction == .login || model.officialAction == .logout)
    }

    private var gatewayFields: some View {
        Group {
            VStack(alignment: .leading, spacing: 6) {
                Text("名称")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("例如：AutoBits 付费", text: $name)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("当前网关的调用 Key")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                SecureField("输入此网关签发的调用 Key", text: $key)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("调用 API 基础地址（可含路径）")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("http://127.0.0.1:8081", text: $gateway)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }

            ModelCatalogAddressFields(shared: $sharedCatalog, url: $catalogURL)
            Toggle("保存时读取模型列表", isOn: $readModels)
            Text("支持 /proxy/v1 等 API 前缀；未提供模型列表的网关可手动填写模型 ID。Claude 需 Messages 接口，Codex 需 Responses，Antigravity 可选 Chat Completions 或 Gemini GenerateContent。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            Label("读取列表不会发起推理；取消读取时不校验 Key。Key 以权限 600 保存于本机。",
                  systemImage: "lock.shield")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            if !model.addProfileError.isEmpty {
                Text(model.addProfileError)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.orange)
                    .textSelection(.enabled)
            }
            if !model.addProfileStatus.isEmpty {
                Text(model.addProfileStatus)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button {
                    Task {
                        if await model.addProfile(name: name, key: key, gateway: gateway, readModels: readModels, modelCatalogURL: sharedCatalog ? "" : catalogURL) {
                            key = ""
                            model.launchScope = .workbench
                            dismiss()
                        }
                    }
                } label: {
                    if model.isAddingProfile {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("保存配置")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || key.isEmpty || gateway.isEmpty || model.isAddingProfile || (!sharedCatalog && catalogURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                .keyboardShortcut(.defaultAction)
            }
        }
    }
}

private struct OfficialAccountSettings: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmLogout = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HarnessIcon(client: .codex).frame(width: 22, height: 22)
                Text(model.officialStatus.label).font(.headline)
                Spacer()
                Button("检查登录状态") { Task { await model.manageOfficialCodex(.status) } }
                    .disabled(model.officialAction != nil)
            }
            Text("在浏览器完成 ChatGPT 授权。此电脑上的工作台共用一个官方账号，模型与额度由 Codex 提供。系统 CLI 和 API 网关配置保持原样。")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            if model.officialRunning {
                Text("切换或退出账号前，请先结束使用此账号的会话。").foregroundStyle(.secondary)
            }
            if !model.officialNotice.isEmpty {
                Text(model.officialNotice).font(.callout).foregroundStyle(.orange)
            }
            HStack {
                if let action = model.officialAction {
                    ProgressView().controlSize(.small)
                    if action == .login {
                        Text("请在浏览器中完成授权")
                        Spacer()
                        Button("取消登录") { model.cancelOfficialLogin() }
                    } else {
                        Text(action == .status ? "正在检查登录状态…" : "正在退出…")
                    }
                } else if model.officialStatus == .signedIn {
                    Button("退出登录", role: .destructive) { confirmLogout = true }
                        .disabled(model.officialRunning)
                    Spacer()
                    Button("使用此账号") {
                        model.activeClient = .codex
                        model.launchScope = .official
                        dismiss()
                    }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                } else {
                    Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("登录 ChatGPT") { Task { await model.manageOfficialCodex(.login) } }
                        .disabled(model.officialRunning)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .task { await model.manageOfficialCodex(.status) }
        .confirmationDialog("退出工作台的 ChatGPT 账号？", isPresented: $confirmLogout, titleVisibility: .visible) {
            Button("退出登录", role: .destructive) { Task { await model.manageOfficialCodex(.logout) } }
        } message: {
            Text("本机的对话历史会保留，下次恢复需要先登录。不会退出系统 CLI。")
        }
    }
}
