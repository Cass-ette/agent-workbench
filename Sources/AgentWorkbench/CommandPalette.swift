import SwiftUI

struct CommandPaletteItem: Identifiable {
    let id: String
    let group: String
    let title: String
    let subtitle: String
    let icon: String
    let shortcut: String
    let keywords: String
    let action: () -> Void
}

struct CommandPaletteSheet: View {
    @ObservedObject var model: ManagerModel
    @Binding var isPresented: Bool
    @Binding var isDiffPresented: Bool
    @Binding var isSetupCollapsed: Bool
    let onOpenPhone: () -> Void
    @Environment(\.workbenchPalette) private var palette
    @State private var query = ""
    @State private var cursor = 0
    @FocusState private var searchFocused: Bool

    private var items: [CommandPaletteItem] {
        var list: [CommandPaletteItem] = []
        if let active = model.selectedTerminal, active.sshHost == nil {
            list.append(CommandPaletteItem(
                id: "act:fork", group: "核心动作", title: "换 API 继续（注入当前上下文）",
                subtitle: "保留原对话，分支到另一套调用配置或模型", icon: "arrow.triangle.branch", shortcut: "",
                keywords: "api fork branch switch 换api 分支 注入 上下文",
                action: { isPresented = false; Task { await model.openForkForSession(active) } }
            ))
            if active.client == .codex && active.chat == nil {
                let inChat = model.conversationTabs.contains(active.id)
                list.append(CommandPaletteItem(
                    id: "act:mode", group: "核心动作",
                    title: inChat ? "切回终端视图" : "切换到图形对话视图",
                    subtitle: "同一会话无缝切换终端与图形界面",
                    icon: inChat ? "terminal" : "bubble.left.and.bubble.right", shortcut: "⌘⇧M",
                    keywords: "terminal chat view 终端 图形 对话 切换",
                    action: { isPresented = false; model.showConversation(!inChat, for: active) }
                ))
            }
        }
        list.append(CommandPaletteItem(
            id: "act:diff", group: "核心动作",
            title: isDiffPresented ? "关闭变更审阅与 Worktree 面板" : "打开变更审阅与 Worktree 面板",
            subtitle: "查看 Git Diff、撤销单文件或创建并行 Worktree",
            icon: "doc.text.magnifyingglass", shortcut: "⌘⇧D",
            keywords: "git diff changes worktree 变更 审阅 差异 分支 隔离",
            action: { isPresented = false; isDiffPresented.toggle() }
        ))
        if !model.terminalSessions.isEmpty {
            list.append(CommandPaletteItem(
                id: "act:setup", group: "核心动作",
                title: isSetupCollapsed ? "展开新任务配置栏" : "收起新任务配置栏",
                subtitle: "切换顶部新任务启动栏显示", icon: "slider.horizontal.below.rectangle", shortcut: "",
                keywords: "setup launch config 新任务 配置 展开 收起",
                action: { isPresented = false; isSetupCollapsed.toggle() }
            ))
        }
        list.append(contentsOf: [
            CommandPaletteItem(id: "act:history", group: "核心动作", title: "浏览全部本地对话历史",
                               subtitle: "跨项目恢复、分支、归档与分类", icon: "clock.arrow.circlepath", shortcut: "",
                               keywords: "history resume 历史 恢复 归档 分类",
                               action: { isPresented = false; Task { await model.showGlobalHistory() } }),
            CommandPaletteItem(id: "act:ssh", group: "核心动作", title: "在 SSH 服务器直接运行",
                               subtitle: "连接远端主机直接启动 CLI", icon: "server.rack", shortcut: "",
                               keywords: "ssh remote server 服务器 远端",
                               action: { isPresented = false; model.showSSHSetup() }),
            CommandPaletteItem(id: "act:phone", group: "核心动作", title: "手机连接与接续",
                               subtitle: "扫码或 SSH 中转从手机接续电脑任务", icon: "iphone", shortcut: "",
                               keywords: "phone mobile qr relay 手机 扫码 接续",
                               action: { isPresented = false; onOpenPhone() }),
            CommandPaletteItem(id: "act:tools", group: "核心动作", title: "工具与插件（MCP / 技能）",
                               subtitle: "管理隔离环境的 MCP 服务与技能", icon: "puzzlepiece.extension", shortcut: "",
                               keywords: "tools mcp plugins skills 工具 插件 技能",
                               action: { isPresented = false; model.isToolsPresented = true }),
        ])
        for profile in model.profiles {
            let active = profile.id == model.selectedProfileID && model.launchScope == .workbench
            list.append(CommandPaletteItem(
                id: "profile:\(profile.id)", group: "快速切换调用配置",
                title: profile.name + (active ? " · 当前" : ""),
                subtitle: profile.gateway ?? model.defaultGateway,
                icon: "key.horizontal", shortcut: "",
                keywords: "api profile key \(profile.name) \(profile.gateway ?? "")",
                action: {
                    isPresented = false
                    model.launchScope = .workbench
                    Task { await model.selectProfile(profile) }
                }
            ))
        }
        for tab in model.tabLayout.tabs {
            let live = model.terminalSessions.first { $0.id == tab.id }
            let matched = live == nil ? tab.resolve(model.navigatorRows) : nil
            let label = live?.title ?? tab.title ?? matched?.title ?? "\(tab.client.title) · \(tab.workspaceName)"
            list.append(CommandPaletteItem(
                id: "tab:\(tab.id.uuidString)", group: live == nil ? "待恢复标签" : "已打开会话",
                title: label,
                subtitle: "\(model.profileName(for: tab)) · \(tab.workspace)",
                icon: live == nil ? "clock.arrow.circlepath" : "folder", shortcut: "",
                keywords: "\(label) \(tab.workspace) \(tab.client.title) \(tab.model)",
                action: { isPresented = false; model.selectTab(tab.id) }
            ))
        }
        for row in model.navigatorRows.prefix(40) where !row.isArchived {
            list.append(CommandPaletteItem(
                id: "history:\(row.history_ref)", group: "历史对话",
                title: row.title,
                subtitle: "\(row.clientKind.title) · \(row.isGlobal ? "系统 CLI" : row.profile_name) · \(row.workspace)",
                icon: "clock.arrow.circlepath", shortcut: "",
                keywords: "\(row.title) \(row.workspace) \(row.model) \(row.profile_name) \(row.project_path ?? "") \(row.clientKind.title)",
                action: { isPresented = false; model.openNavigatorEntry(row) }
            ))
        }
        return list
    }

    private var filtered: [CommandPaletteItem] {
        let terms = query.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return Array(items.prefix(24)) }
        return Array(items.filter { item in
            let hay = "\(item.title) \(item.subtitle) \(item.keywords)"
            return terms.allSatisfy { hay.localizedCaseInsensitiveContains($0) }
        }.prefix(32))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索项目、会话、API 配置或动作…", text: $query)
                    .textFieldStyle(.plain).font(.system(size: 14))
                    .focused($searchFocused)
                    .onSubmit {
                        let list = filtered
                        if cursor >= 0 && cursor < list.count { list[cursor].action() }
                    }
                    .onKeyPress(.downArrow) {
                        cursor = min(cursor + 1, max(0, filtered.count - 1))
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        cursor = max(cursor - 1, 0)
                        return .handled
                    }
                Button("关闭") { isPresented = false }
                    .keyboardShortcut(.cancelAction).buttonStyle(.borderless).font(.caption)
            }
            .padding(14)
            Divider()
            let results = filtered
            if results.isEmpty {
                Text("没有匹配的命令或会话").font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                            Button(action: item.action) {
                                HStack(spacing: 10) {
                                    Image(systemName: item.icon)
                                        .foregroundStyle(index == cursor ? palette.color("accent") : palette.color("muted"))
                                        .frame(width: 18)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.title).font(.callout.weight(.medium)).lineLimit(1)
                                        if !item.subtitle.isEmpty {
                                            Text(item.subtitle).font(.caption).foregroundStyle(.secondary)
                                                .lineLimit(1).truncationMode(.middle)
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    Text(item.shortcut.isEmpty ? item.group : item.shortcut)
                                        .font(.system(size: 11, design: item.shortcut.isEmpty ? .default : .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 10).padding(.vertical, 7)
                                .background(index == cursor ? palette.color("surface0") : .clear,
                                            in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }.padding(8)
                }
            }
        }
        .frame(width: 580, height: 420)
        .background(palette.color("base"))
        .onChange(of: query) { _, _ in cursor = 0 }
        .onAppear {
            searchFocused = true
            Task { await model.refreshNavigator() }
        }
    }
}
