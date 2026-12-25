import SwiftUI

struct NavigatorProject: Identifiable {
    let id: String
    var tabs: [WorkspaceTab] = []
    var history: [LocalHistoryEntry] = []
    var name: String { URL(fileURLWithPath: id).lastPathComponent }

    static func groups(pinned: [String], recent: [String], tabs: [WorkspaceTab], history: [LocalHistoryEntry],
                       profiles: [KeyProfile], query: String, attention: Set<UUID>?) -> [Self] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        func matches(_ values: String...) -> Bool {
            term.isEmpty || values.contains { $0.localizedCaseInsensitiveContains(term) }
        }
        let labels = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0.name) })
        let active = history.filter { !$0.isArchived && !$0.workspace.isEmpty }
        let byRef = Dictionary(grouping: active, by: \.history_ref)
        let byThread = Dictionary(grouping: active, by: \.sessionID)
        var projects: [String: NavigatorProject] = [:]
        var order: [String] = []
        func include(_ path: String) {
            guard !path.isEmpty, projects[path] == nil else { return }
            order.append(path)
            projects[path] = Self(id: path)
        }
        var open = Set<String>()
        for tab in tabs {
            let rows = tab.reference.flatMap { byRef[$0] } ?? tab.thread.flatMap { byThread[$0] } ?? []
            let entry = tab.resolve(rows)
            if let entry { open.insert(entry.id) }
            guard attention?.contains(tab.id) != false,
                  matches(tab.projectKey, tab.client.title, tab.model, tab.title ?? "", labels[tab.profileID] ?? entry?.profile_name ?? "",
                          entry?.title ?? "", entry?.project_path ?? "") else { continue }
            include(tab.projectKey)
            projects[tab.projectKey]?.tabs.append(tab)
        }
        if attention == nil {
            for path in pinned + recent where matches(path) { include(path) }
            for row in active where !open.contains(row.id) {
                guard matches(row.workspace, row.title, row.clientKind.title, row.model, row.profile_name,
                              labels[row.profile_id] ?? "", row.project_path ?? "") else { continue }
                include(row.workspace)
                projects[row.workspace]?.history.append(row)
            }
        }
        var seen = Set<String>()
        return (pinned + order).compactMap { seen.insert($0).inserted ? projects[$0] : nil }
    }
}

struct ProjectNavigator: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.workbenchPalette) private var palette
    @AppStorage("navigator.pinned") private var pins = Data()
    @State private var query = ""
    @State private var attentionOnly = false
    @State private var expanded = Set<String>()
    @State private var collapsed = Set<String>()
    @FocusState private var searching: Bool

    private var pinned: [String] { (try? JSONDecoder().decode([String].self, from: pins)) ?? [] }
    private var attention: Set<UUID> {
        Set(model.terminalSessions.compactMap { session in
            let activity = model.activity(session)
            return (session.isRunning ? activity.needsAttention : activity.unread) ? session.id : nil
        })
    }
    private var groups: [NavigatorProject] {
        NavigatorProject.groups(pinned: pinned, recent: [model.workspace] + model.workspaces,
                                tabs: model.tabLayout.tabs, history: model.navigatorRows, profiles: model.profiles,
                                query: query, attention: attentionOnly ? attention : nil)
    }

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 6) {
                Button { searching = true } label: { Image(systemName: "magnifyingglass") }
                    .help("筛选侧栏项目和会话（全局命令面板 ⌘K）")
                TextField("项目、路径、分类、会话或配置", text: $query)
                    .textFieldStyle(.plain).focused($searching)
                    .onExitCommand { query = ""; searching = false }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                }
            }
            .buttonStyle(.plain).font(.callout).padding(7)
            .background(palette.color("base"), in: RoundedRectangle(cornerRadius: 6))
            .padding(.horizontal, 10)
            HStack {
                Text("运行中 \(model.runningSessionCount)").foregroundStyle(.secondary)
                Spacer()
                Button { attentionOnly.toggle() } label: {
                    Label("需我处理 \(attention.count)", systemImage: attentionOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }.foregroundStyle(palette.color(attentionOnly ? "accent" : "muted"))
                Button { Task { await model.refreshNavigator() } } label: { Image(systemName: "arrow.clockwise") }
                    .help("刷新工作台项目历史")
            }.buttonStyle(.plain).font(.caption).padding(.horizontal, 14)
            if !model.navigatorNotice.isEmpty {
                Text(model.navigatorNotice).font(.caption).foregroundStyle(.orange)
            }
            let projects = groups
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if projects.isEmpty {
                            Text(attentionOnly ? "暂无待处理会话" : "没有匹配的项目")
                                .foregroundStyle(.secondary).padding(8)
                        }
                        ForEach(projects) { project in
                            folder(project)
                            if !collapsed.contains(project.id) || !query.isEmpty || attentionOnly {
                                ForEach(project.tabs) { tab in tabRow(tab).id(tab.id) }
                                let limit = !query.isEmpty || expanded.contains(project.id) ? project.history.count :
                                    (project.tabs.isEmpty ? 1 : 0)
                                ForEach(project.history.prefix(limit)) { entry in historyRow(entry) }
                            }
                        }
                    }.padding(.horizontal, 6).padding(.bottom, 8)
                }
                .onChange(of: model.selectedTerminalID) { _, id in
                    if let id, !searching {
                        if let session = model.selectedTerminal { collapsed.remove(session.workspace) }
                        proxy.scrollTo(id)
                    }
                }
            }
        }
    }

    private func folder(_ project: NavigatorProject) -> some View {
        let path = project.id
        let isPinned = pinned.contains(path)
        let isCurrent = model.workspace == path
        let hasMore = project.history.count > (project.tabs.isEmpty ? 1 : 0)
        let isExpanded = expanded.contains(path) || (!hasMore && !collapsed.contains(path))
        return HStack(spacing: 5) {
            Button {
                if isExpanded {
                    expanded.remove(path)
                    collapsed.insert(path)
                } else {
                    collapsed.remove(path)
                    expanded.insert(path)
                }
            } label: {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption2).frame(width: 14, height: 22).contentShape(Rectangle())
            }.opacity(project.history.isEmpty && project.tabs.isEmpty ? 0 : 1)
                .disabled(!query.isEmpty || attentionOnly).help("展开或收起项目会话")
            Button {
                if let tab = project.tabs.first, tab.sshHost != nil { model.selectTab(tab.id) }
                else { model.setWorkspace(path) }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isCurrent ? "folder.fill" : "folder")
                        .foregroundStyle(palette.color(isCurrent ? "accent" : "muted"))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(project.tabs.first?.sshHost.map { "SSH · \($0)" } ?? project.name).font(.system(size: 12, weight: .semibold))
                        Text(project.tabs.first?.sshHost == nil ? (path as NSString).deletingLastPathComponent : path)
                            .font(.system(size: 10)).foregroundStyle(.secondary).truncationMode(.head)
                    }
                    Spacer(minLength: 0)
                    if hasMore && !isExpanded && query.isEmpty {
                        Text("\(project.history.count)").monospacedDigit().font(.caption2).foregroundStyle(.secondary)
                    }
                }.lineLimit(1).contentShape(Rectangle())
            }.help(project.tabs.first?.sshHost == nil ? "将新任务目录设为 \(path)，不改变调用配置" : "查看远端任务 \(path)")
            Button {
                let next = isPinned ? pinned.filter { $0 != path } : [path] + pinned
                if let data = try? JSONEncoder().encode(next) { pins = data }
            } label: {
                Image(systemName: isPinned ? "pin.fill" : "pin").font(.caption)
                    .foregroundStyle(palette.color(isPinned ? "accent" : "overlay1")).frame(width: 18, height: 24)
            }.help(isPinned ? "取消置顶" : "置顶项目").disabled(project.tabs.first?.sshHost != nil)
        }.buttonStyle(.plain).padding(.horizontal, 5).padding(.top, 5)
    }

    private func dotColor(_ kind: SessionStatusDotKind) -> Color {
        switch kind {
        case .running: palette.color("green")
        case .approval: palette.color("peach")
        case .unread: palette.color("accent")
        case .failed: palette.color("red")
        case .ended: palette.color("overlay0")
        }
    }

    private func tabRow(_ tab: WorkspaceTab) -> some View {
        let session = model.terminalSessions.first { $0.id == tab.id }
        let matchedEntry = session == nil ? tab.resolve(model.navigatorRows) : nil
        let activity = session.map(model.activity)
        let dot = activity?.dotKind(running: session?.isRunning == true)
        let profile = model.profileName(for: tab)
        let status = activity?.label(running: session?.isRunning == true) ??
            (tab.sshHost != nil ? "重新连接" : tab.id == model.restoringTabID ? "正在核对" : "待恢复")
        return Button { model.selectTab(tab.id) } label: {
            HStack(spacing: 7) {
                HarnessIcon(client: tab.client).accessibilityLabel(tab.client.title)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session?.title ?? tab.title ?? matchedEntry?.title ?? "\(tab.client.title) · \(tab.model)").font(.callout)
                    Text("\(status) · \(profile)" + (activity?.remote == true ? " · 移动端控制" : ""))
                        .font(.caption).foregroundStyle(palette.color(activity?.needsAttention == true ? "accent" : "muted"))
                }.lineLimit(1)
                Spacer(minLength: 0)
                if let dot {
                    Circle().fill(dotColor(dot)).frame(width: 7, height: 7)
                        .accessibilityLabel(dot == .approval ? "待审批" : dot == .unread ? "新回复" : dot == .failed ? "失败" : dot == .running ? "运行中" : "已结束")
                } else if let date = activity?.lastActivity {
                    Text(date, style: .time).monospacedDigit().font(.caption2).foregroundStyle(.secondary)
                }
            }.padding(.leading, 20).padding(.trailing, 7).padding(.vertical, 4).contentShape(Rectangle())
                .background(tab.id == model.tabLayout.selected ? palette.color("accent").opacity(0.13) : .clear,
                            in: RoundedRectangle(cornerRadius: 6))
        }.buttonStyle(.plain).help("\(tab.workspace)\n\(profile) · \(tab.model)")
    }

    private func historyRow(_ entry: LocalHistoryEntry) -> some View {
        Button { model.openNavigatorEntry(entry) } label: {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath").font(.caption)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title).font(.callout)
                    if let path = entry.project_path, !path.isEmpty {
                        Text(path).font(.caption2)
                    }
                }
                Spacer(minLength: 0)
                Text(entry.clientKind.title).font(.caption2)
            }.lineLimit(1).foregroundStyle(.secondary).padding(.leading, 23).padding(.trailing, 6)
                .padding(.vertical, 3).contentShape(Rectangle())
        }.buttonStyle(.plain).help("用原配置恢复「\(entry.title)」\n\(entry.workspace)\n\(entry.profile_name) · \(entry.model)")
    }
}
