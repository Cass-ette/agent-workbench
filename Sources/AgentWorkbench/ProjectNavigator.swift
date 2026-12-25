import SwiftUI

struct NavigatorThreadNode: Identifiable, Equatable {
    enum Kind: Equatable {
        case tab(WorkspaceTab)
        case history(LocalHistoryEntry)
    }

    let id: String
    let kind: Kind
    let depth: Int
    let isFork: Bool
    let nestedUnderParent: Bool
    let forkSourceRef: String?
    let forkSourceID: String?
    let forkSourceTitle: String?
    let forkSourceProfile: String?
    let updatedAt: Int
}

struct NavigatorProject: Identifiable {
    let id: String
    var tabs: [WorkspaceTab] = []
    var history: [LocalHistoryEntry] = []
    var name: String { URL(fileURLWithPath: id).lastPathComponent }
    var parentName: String { URL(fileURLWithPath: id).deletingLastPathComponent().lastPathComponent }

    static func threadAssignmentKey(ref: String?, threadID: String?, tabID: UUID? = nil) -> String? {
        if let ref, !ref.isEmpty { return "ref:\(ref)" }
        if let threadID, !threadID.isEmpty { return "thread:\(threadID)" }
        if let tabID { return "tab:\(tabID.uuidString)" }
        return nil
    }

    static func assignedWorkspace(ref: String?, threadID: String?, tabID: UUID? = nil,
                                  assignments: [String: String]) -> String? {
        if let ref, !ref.isEmpty, let target = assignments["ref:\(ref)"], !target.isEmpty { return target }
        if let threadID, !threadID.isEmpty, let target = assignments["thread:\(threadID)"], !target.isEmpty { return target }
        if let tabID, let target = assignments["tab:\(tabID.uuidString)"], !target.isEmpty { return target }
        return nil
    }

    static func reorderProjects(visible: [String], savedOrder: [String], source: String, target: String) -> [String] {
        guard source != target else { return savedOrder }
        var list: [String] = []
        var seen = Set<String>()
        for path in visible + savedOrder where !path.isEmpty && seen.insert(path).inserted {
            list.append(path)
        }
        guard let from = list.firstIndex(of: source), let to = list.firstIndex(of: target) else { return list }
        let item = list.remove(at: from)
        list.insert(item, at: to)
        return list
    }

    static func groups(pinned: [String], recent: [String], tabs: [WorkspaceTab], history: [LocalHistoryEntry],
                       profiles: [KeyProfile], query: String, attention: Set<UUID>?,
                       customOrder: [String] = [], hidden: Set<String> = [],
                       assignments: [String: String] = [:]) -> [Self] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        func matches(_ values: String...) -> Bool {
            term.isEmpty || values.contains { $0.localizedCaseInsensitiveContains(term) }
        }
        let labels = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0.name) })
        let active = history.filter { !$0.isArchived && !$0.workspace.isEmpty }
        let byRef = Dictionary(grouping: active, by: \.history_ref)
        let byThread = Dictionary(grouping: active, by: \.sessionID)
        var projects: [String: NavigatorProject] = [:]
        var discovered: [String] = []
        func include(_ path: String) {
            guard !path.isEmpty else { return }
            if attention == nil && hidden.contains(path) { return }
            guard projects[path] == nil else { return }
            discovered.append(path)
            projects[path] = Self(id: path)
        }
        var open = Set<String>()
        for tab in tabs {
            let rows = tab.reference.flatMap { byRef[$0] } ?? tab.thread.flatMap { byThread[$0] } ?? []
            let entry = tab.resolve(rows)
            if let entry { open.insert(entry.id) }
            let targetPath: String = {
                if tab.sshHost != nil { return tab.projectKey }
                if let assigned = assignedWorkspace(ref: tab.reference ?? entry?.history_ref,
                                                    threadID: tab.thread ?? entry?.sessionID,
                                                    tabID: tab.id, assignments: assignments) {
                    return assigned
                }
                return tab.projectKey
            }()
            guard attention?.contains(tab.id) != false,
                  matches(targetPath, tab.projectKey, tab.client.title, tab.model, tab.title ?? "",
                          labels[tab.profileID] ?? entry?.profile_name ?? "",
                          entry?.title ?? "", entry?.project_path ?? "", entry?.fork_source_title ?? "") else { continue }
            include(targetPath)
            projects[targetPath]?.tabs.append(tab)
        }
        if attention == nil {
            for path in pinned + customOrder + recent where matches(path) { include(path) }
            for row in active where !open.contains(row.id) {
                let targetPath = assignedWorkspace(ref: row.history_ref, threadID: row.sessionID,
                                                   assignments: assignments) ?? row.workspace
                guard matches(targetPath, row.workspace, row.title, row.clientKind.title, row.model, row.profile_name,
                              labels[row.profile_id] ?? "", row.project_path ?? "", row.fork_source_title ?? "") else { continue }
                include(targetPath)
                projects[targetPath]?.history.append(row)
            }
        }
        var seen = Set<String>()
        return (pinned + customOrder + discovered).compactMap { path in
            seen.insert(path).inserted ? projects[path] : nil
        }
    }

    /// Build a clean, non-redundant thread list for a project, nesting forked branches directly
    /// under their parent thread when present (capped at depth 2 so narrow sidebars stay crisp).
    @MainActor
    func threadTree(sessions: [TerminalSession], allHistory: [LocalHistoryEntry]) -> [NavigatorThreadNode] {
        struct RawNode {
            let id: String
            let kind: NavigatorThreadNode.Kind
            let ref: String?
            let threadID: String?
            let forkRef: String?
            let forkID: String?
            let forkTitle: String?
            let forkProfile: String?
            let updatedAt: Int
        }

        let byRef = Dictionary(grouping: allHistory, by: \.history_ref)
        let byThread = Dictionary(grouping: allHistory, by: \.sessionID)
        var raw: [RawNode] = []
        raw.reserveCapacity(tabs.count + history.count)

        for tab in tabs {
            let live = sessions.first { $0.id == tab.id }
            let rows = tab.reference.flatMap { byRef[$0] } ?? tab.thread.flatMap { byThread[$0] } ?? []
            let matched = tab.resolve(rows)
            let forkRef = live?.forkSourceRef ?? matched?.fork_source_ref
            let forkID = live?.forkSourceID ?? matched?.fork_source_id
            let forkTitle = live?.forkSourceTitle ?? matched?.fork_source_title
            let forkProfile = live?.forkSourceProfile ?? matched?.fork_source_profile
            raw.append(RawNode(
                id: "tab:\(tab.id.uuidString)",
                kind: .tab(tab),
                ref: tab.reference ?? matched?.history_ref,
                threadID: tab.thread ?? live?.threadID ?? matched?.sessionID,
                forkRef: forkRef,
                forkID: forkID,
                forkTitle: forkTitle,
                forkProfile: forkProfile,
                updatedAt: matched?.updated_at ?? Int(live?.openedAt.timeIntervalSince1970 ?? 0)
            ))
        }
        for entry in history {
            raw.append(RawNode(
                id: "hist:\(entry.history_ref)",
                kind: .history(entry),
                ref: entry.history_ref,
                threadID: entry.sessionID,
                forkRef: entry.fork_source_ref,
                forkID: entry.fork_source_id,
                forkTitle: entry.fork_source_title,
                forkProfile: entry.fork_source_profile,
                updatedAt: entry.updated_at
            ))
        }

        var indexByRef: [String: String] = [:]
        var indexByThread: [String: String] = [:]
        for node in raw {
            if let r = node.ref, !r.isEmpty, indexByRef[r] == nil { indexByRef[r] = node.id }
            if let t = node.threadID, !t.isEmpty, indexByThread[t] == nil { indexByThread[t] = node.id }
        }

        var children: [String: [RawNode]] = [:]
        var parentOf: [String: String] = [:]
        for node in raw {
            let parentID = (node.forkRef.flatMap { indexByRef[$0] }) ?? (node.forkID.flatMap { indexByThread[$0] })
            if let parentID, parentID != node.id {
                parentOf[node.id] = parentID
                children[parentID, default: []].append(node)
            }
        }

        var ordered: [NavigatorThreadNode] = []
        var visited = Set<String>()
        func emit(_ node: RawNode, depth: Int, nested: Bool) {
            guard visited.insert(node.id).inserted else { return }
            let isFork = !(node.forkRef ?? "").isEmpty || !(node.forkID ?? "").isEmpty || !(node.forkTitle ?? "").isEmpty
            ordered.append(NavigatorThreadNode(
                id: node.id,
                kind: node.kind,
                depth: min(depth, 2),
                isFork: isFork,
                nestedUnderParent: nested,
                forkSourceRef: node.forkRef,
                forkSourceID: node.forkID,
                forkSourceTitle: node.forkTitle,
                forkSourceProfile: node.forkProfile,
                updatedAt: node.updatedAt
            ))
            for child in children[node.id] ?? [] {
                emit(child, depth: depth + 1, nested: true)
            }
        }

        for node in raw where parentOf[node.id] == nil {
            emit(node, depth: 0, nested: false)
        }
        // Any cycle leftovers still appear cleanly at root.
        for node in raw where !visited.contains(node.id) {
            emit(node, depth: 0, nested: false)
        }
        return ordered
    }
}

enum RelativeTimeLabel {
    static func format(timestamp: Int, now: Date = Date()) -> String {
        guard timestamp > 0 else { return "" }
        let delta = max(0, Int(now.timeIntervalSince1970) - timestamp)
        if delta < 60 { return "刚刚" }
        if delta < 3600 { return "\(delta / 60)m" }
        if delta < 86_400 { return "\(delta / 3600)h" }
        if delta < 172_800 { return "昨天" }
        if delta < 604_800 { return "\(delta / 86_400)d" }
        let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
        let formatter = DateFormatter()
        formatter.dateFormat = "M/d"
        return formatter.string(from: date)
    }
}

struct ProjectNavigator: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.workbenchPalette) private var palette
    @AppStorage("navigator.pinned") private var pins = Data()
    @AppStorage("navigator.projectOrder") private var orderData = Data()
    @AppStorage("navigator.hiddenProjects") private var hiddenData = Data()
    @AppStorage("navigator.threadProjects") private var assignmentData = Data()
    @State private var query = ""
    @State private var attentionOnly = false
    @State private var expandedAll = Set<String>()
    @State private var collapsed = Set<String>()
    @State private var showHiddenList = false
    @State private var hoveredProject: String?
    @State private var hoveredRow: String?
    @State private var dropTargetedProject: String?
    @State private var draggingKind: String? // "project" or "thread"
    @FocusState private var searching: Bool

    private let defaultVisibleThreads = 5

    private var pinned: [String] { (try? JSONDecoder().decode([String].self, from: pins)) ?? [] }
    private var projectOrder: [String] { (try? JSONDecoder().decode([String].self, from: orderData)) ?? [] }
    private var hiddenProjects: [String] { (try? JSONDecoder().decode([String].self, from: hiddenData)) ?? [] }
    private var threadAssignments: [String: String] { (try? JSONDecoder().decode([String: String].self, from: assignmentData)) ?? [:] }

    private func savePinned(_ next: [String]) {
        if let data = try? JSONEncoder().encode(next) { pins = data }
    }
    private func saveOrder(_ next: [String]) {
        if let data = try? JSONEncoder().encode(next) { orderData = data }
    }
    private func saveHidden(_ next: [String]) {
        if let data = try? JSONEncoder().encode(next) { hiddenData = data }
    }
    private func saveAssignments(_ next: [String: String]) {
        if let data = try? JSONEncoder().encode(next) { assignmentData = data }
    }
    private func hideProject(_ path: String) {
        var next = hiddenProjects
        if !next.contains(path) { next.append(path) }
        saveHidden(next)
        if pinned.contains(path) { savePinned(pinned.filter { $0 != path }) }
    }
    private func unhideProject(_ path: String) {
        saveHidden(hiddenProjects.filter { $0 != path })
        collapsed.remove(path)
    }
    private func assignThread(key: String, naturalWorkspace: String?, to targetPath: String) {
        var next = threadAssignments
        if let naturalWorkspace, naturalWorkspace == targetPath {
            next.removeValue(forKey: key)
        } else {
            next[key] = targetPath
        }
        saveAssignments(next)
        unhideProject(targetPath)
    }
    private func resetThreadAssignment(ref: String?, threadID: String?, tabID: UUID?) {
        var next = threadAssignments
        if let ref, !ref.isEmpty { next.removeValue(forKey: "ref:\(ref)") }
        if let threadID, !threadID.isEmpty { next.removeValue(forKey: "thread:\(threadID)") }
        if let tabID { next.removeValue(forKey: "tab:\(tabID.uuidString)") }
        saveAssignments(next)
    }

    private var attention: Set<UUID> {
        Set(model.terminalSessions.compactMap { session in
            let activity = model.activity(session)
            return (session.isRunning ? activity.needsAttention : activity.unread) ? session.id : nil
        })
    }
    private var groups: [NavigatorProject] {
        NavigatorProject.groups(pinned: pinned, recent: [model.workspace] + model.workspaces,
                                tabs: model.tabLayout.tabs, history: model.navigatorRows, profiles: model.profiles,
                                query: query, attention: attentionOnly ? attention : nil,
                                customOrder: projectOrder, hidden: Set(hiddenProjects),
                                assignments: threadAssignments)
    }

    var body: some View {
        let projects = groups
        let nameCounts = Dictionary(grouping: projects, by: { $0.name.lowercased() }).mapValues(\.count)
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Button { searching = true } label: { Image(systemName: "magnifyingglass") }
                    .foregroundStyle(palette.color("muted"))
                    .help("筛选侧栏项目和会话（全局命令面板 ⌘K）")
                TextField("筛选项目或对话", text: $query)
                    .textFieldStyle(.plain).focused($searching)
                    .onExitCommand { query = ""; searching = false }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(palette.color("muted")) }
                }
            }
            .buttonStyle(.plain).font(.callout).padding(.horizontal, 8).padding(.vertical, 6)
            .background(palette.color("base"), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.color("surface1").opacity(0.7)))
            .padding(.horizontal, 10)

            HStack(spacing: 8) {
                Text("运行中 \(model.runningSessionCount)").foregroundStyle(.secondary)
                Spacer()
                Button { attentionOnly.toggle() } label: {
                    HStack(spacing: 3) {
                        Circle().fill(palette.color(attention.isEmpty ? "overlay0" : "peach")).frame(width: 6, height: 6)
                        Text("需处理 \(attention.count)")
                    }
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(attentionOnly ? palette.color("accent").opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 5))
                }
                .foregroundStyle(palette.color(attentionOnly ? "accent" : "muted"))
                Button { Task { await model.refreshNavigator() } } label: { Image(systemName: "arrow.clockwise") }
                    .foregroundStyle(palette.color("muted"))
                    .help("刷新项目与对话列表")
            }
            .buttonStyle(.plain).font(.caption).padding(.horizontal, 12)

            if !model.navigatorNotice.isEmpty {
                Text(model.navigatorNotice).font(.caption).foregroundStyle(.orange).padding(.horizontal, 12)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if projects.isEmpty {
                            Text(attentionOnly ? "暂无待处理会话" : "没有匹配的项目或对话")
                                .font(.caption).foregroundStyle(.secondary).padding(12)
                        }
                        ForEach(projects) { project in
                            let nodes = project.threadTree(sessions: model.terminalSessions, allHistory: model.navigatorRows)
                            let disambiguate = (nameCounts[project.name.lowercased()] ?? 0) > 1
                            let isCollapsed = collapsed.contains(project.id) && query.isEmpty && !attentionOnly
                            folder(project, visiblePaths: projects.map(\.id), threadCount: nodes.count, disambiguate: disambiguate, isCollapsed: isCollapsed)
                            if !isCollapsed {
                                let showAll = !query.isEmpty || attentionOnly || expandedAll.contains(project.id)
                                let visibleNodes = showAll ? nodes : Array(nodes.prefix(defaultVisibleThreads))
                                ForEach(visibleNodes) { node in
                                    threadRow(node, projectID: project.id)
                                }
                                if !showAll && nodes.count > defaultVisibleThreads {
                                    Button { expandedAll.insert(project.id) } label: {
                                        Text("显示其余 \(nodes.count - defaultVisibleThreads) 条对话")
                                            .font(.caption2).foregroundStyle(.secondary)
                                            .padding(.leading, 26).padding(.vertical, 4)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                } else if expandedAll.contains(project.id) && query.isEmpty && !attentionOnly && nodes.count > defaultVisibleThreads {
                                    Button { expandedAll.remove(project.id) } label: {
                                        Text("收起较早对话")
                                            .font(.caption2).foregroundStyle(.secondary)
                                            .padding(.leading, 26).padding(.vertical, 4)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                }
                            }
                        }
                        if !hiddenProjects.isEmpty && !attentionOnly {
                            hiddenProjectsSection
                        }
                    }.padding(.horizontal, 6).padding(.bottom, 10)
                }
                .onChange(of: model.selectedTerminalID) { _, id in
                    if let id, !searching {
                        if let session = model.selectedTerminal { collapsed.remove(session.workspace) }
                        proxy.scrollTo("tab:\(id.uuidString)")
                    }
                }
                .onChange(of: model.workspace) { oldPath, newPath in
                    if oldPath != newPath && !newPath.isEmpty && hiddenProjects.contains(newPath) {
                        unhideProject(newPath)
                    }
                }
            }
        }
    }

    private var hiddenProjectsSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Button { showHiddenList.toggle() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: showHiddenList ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                        Image(systemName: "eye.slash").font(.system(size: 10))
                        Text("已隐藏 \(hiddenProjects.count) 个项目").font(.caption2)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                Spacer()
                if showHiddenList {
                    Button("全部显示") { saveHidden([]); showHiddenList = false }
                        .buttonStyle(.plain).font(.caption2).foregroundStyle(palette.color("accent"))
                }
            }
            .padding(.horizontal, 8).padding(.top, 8)
            if showHiddenList {
                ForEach(hiddenProjects, id: \.self) { path in
                    HStack(spacing: 6) {
                        Text(URL(fileURLWithPath: path).lastPathComponent)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button { unhideProject(path) } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "eye").font(.system(size: 10))
                                Text("显示").font(.caption2)
                            }
                            .foregroundStyle(palette.color("accent"))
                        }
                        .buttonStyle(.plain)
                        .help("恢复显示 \(path)")
                    }
                    .padding(.horizontal, 14).padding(.vertical, 3)
                }
            }
        }
    }

    private func handleDrop(items: [String], onto targetPath: String, visiblePaths: [String]) -> Bool {
        defer { draggingKind = nil; dropTargetedProject = nil }
        guard let payload = items.first else { return false }
        if payload.hasPrefix("project:") {
            let sourcePath = String(payload.dropFirst("project:".count))
            guard !sourcePath.isEmpty, sourcePath != targetPath else { return false }
            let sourcePinned = pinned.contains(sourcePath)
            let targetPinned = pinned.contains(targetPath)
            var nextPinned = pinned
            if sourcePinned && targetPinned {
                nextPinned = NavigatorProject.reorderProjects(visible: visiblePaths.filter { pinned.contains($0) },
                                                              savedOrder: nextPinned, source: sourcePath, target: targetPath)
            } else if sourcePinned && !targetPinned {
                nextPinned.removeAll { $0 == sourcePath }
            } else if !sourcePinned && targetPinned {
                if let idx = nextPinned.firstIndex(of: targetPath) {
                    nextPinned.insert(sourcePath, at: idx)
                } else {
                    nextPinned.append(sourcePath)
                }
            }
            savePinned(nextPinned)
            saveOrder(NavigatorProject.reorderProjects(visible: visiblePaths, savedOrder: projectOrder,
                                                       source: sourcePath, target: targetPath))
            return true
        }
        if payload.hasPrefix("thread:") {
            let body = String(payload.dropFirst("thread:".count))
            let parts = body.split(separator: "\u{1F}", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(parts[0])
            let natural = parts.count > 1 ? String(parts[1]) : nil
            guard !key.isEmpty else { return false }
            assignThread(key: key, naturalWorkspace: natural, to: targetPath)
            return true
        }
        return false
    }

    private func folder(_ project: NavigatorProject, visiblePaths: [String], threadCount: Int, disambiguate: Bool, isCollapsed: Bool) -> some View {
        let path = project.id
        let isSSH = project.tabs.first?.sshHost != nil
        let isPinned = pinned.contains(path)
        let isCurrent = !isSSH && model.workspace == path
        let isHovered = hoveredProject == path
        let isDropTarget = dropTargetedProject == path
        let label = project.tabs.first?.sshHost.map { "SSH · \($0)" }
            ?? (disambiguate && !project.parentName.isEmpty ? "\(project.name) · \(project.parentName)" : project.name)
        let row = HStack(spacing: 4) {
            Button {
                if isSSH, let tab = project.tabs.first {
                    model.selectTab(tab.id)
                } else if threadCount > 0 {
                    if isCollapsed { collapsed.remove(path) } else { collapsed.insert(path) }
                } else {
                    model.setWorkspace(path)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(palette.color("muted"))
                        .frame(width: 10)
                        .opacity(threadCount == 0 ? 0.25 : 0.8)
                    Image(systemName: isCurrent ? "folder.fill" : "folder")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.color(isCurrent || isDropTarget ? "accent" : "muted"))
                    Text(label)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.color(isCurrent || isDropTarget ? "text" : "muted"))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    if isCollapsed && threadCount > 0 {
                        Text("\(threadCount)").font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 5).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isSSH ? "远端任务 \(path)" : "\(path)\n点击展开/收起对话；可拖动调整项目顺序，或将对话拖入归属此项目")

            if !isSSH {
                if isHovered || isCurrent {
                    Button {
                        model.setWorkspace(path)
                        collapsed.remove(path)
                        model.requestLaunch()
                    } label: {
                        Image(systemName: "square.and.pencil").font(.system(size: 11))
                            .foregroundStyle(palette.color("muted")).frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.canLaunch)
                    .help("在 \(project.name) 中新建对话")
                }
                if isPinned || isHovered {
                    Button {
                        savePinned(isPinned ? pinned.filter { $0 != path } : [path] + pinned)
                    } label: {
                        Image(systemName: isPinned ? "pin.fill" : "pin").font(.system(size: 10))
                            .foregroundStyle(palette.color(isPinned ? "accent" : "overlay1")).frame(width: 18, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help(isPinned ? "取消置顶" : "置顶项目")
                }
                if isHovered {
                    Button { hideProject(path) } label: {
                        Image(systemName: "eye.slash").font(.system(size: 10))
                            .foregroundStyle(palette.color("overlay1")).frame(width: 18, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help("从侧栏隐藏项目（不删除本地历史）")
                }
            }
        }
        .padding(.horizontal, 6).padding(.top, 6)
        .background(isDropTarget ? palette.color("accent").opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 7)
                    .stroke(palette.color("accent"), style: StrokeStyle(lineWidth: 1.2, dash: draggingKind == "thread" ? [4, 2] : []))
            }
        }
        .onHover { hovering in hoveredProject = hovering ? path : (hoveredProject == path ? nil : hoveredProject) }
        .contextMenu {
            if !isSSH {
                Button("切换到此目录") {
                    model.setWorkspace(path); collapsed.remove(path)
                }
                Button("在 \(project.name) 中新建对话") {
                    model.setWorkspace(path); collapsed.remove(path); model.requestLaunch()
                }.disabled(!model.canLaunch)
                Button(isPinned ? "取消置顶" : "置顶项目") {
                    savePinned(isPinned ? pinned.filter { $0 != path } : [path] + pinned)
                }
                Divider()
                Button("从侧栏隐藏项目") { hideProject(path) }
            }
        }

        return Group {
            if isSSH {
                row
            } else {
                row
                    .draggable("project:\(path)") {
                        HStack(spacing: 5) {
                            Image(systemName: "folder.fill")
                            Text(label).font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(palette.color("surface0"), in: RoundedRectangle(cornerRadius: 6))
                        .onAppear { draggingKind = "project" }
                    }
                    .dropDestination(for: String.self) { items, _ in
                        handleDrop(items: items, onto: path, visiblePaths: visiblePaths)
                    } isTargeted: { targeted in
                        dropTargetedProject = targeted ? path : (dropTargetedProject == path ? nil : dropTargetedProject)
                    }
            }
        }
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

    private func forkRouteTag(sourceProfile: String?, currentProfile: String) -> String? {
        guard let src = sourceProfile?.trimmingCharacters(in: .whitespacesAndNewlines),
              !src.isEmpty, !currentProfile.isEmpty, src != currentProfile else { return nil }
        return "\(src) → \(currentProfile)"
    }

    @ViewBuilder
    private func threadRow(_ node: NavigatorThreadNode, projectID: String) -> some View {
        switch node.kind {
        case .tab(let tab):
            tabThreadRow(tab, node: node, projectID: projectID).id(node.id)
        case .history(let entry):
            historyThreadRow(entry, node: node, projectID: projectID).id(node.id)
        }
    }

    private func tabThreadRow(_ tab: WorkspaceTab, node: NavigatorThreadNode, projectID: String) -> some View {
        let session = model.terminalSessions.first { $0.id == tab.id }
        let matchedEntry = session == nil ? tab.resolve(model.navigatorRows) : nil
        let activity = session.map(model.activity)
        let dot = activity?.dotKind(running: session?.isRunning == true)
        let isSelected = tab.id == model.tabLayout.selected
        let profile = model.profileName(for: tab)
        let title = session?.title ?? tab.title ?? matchedEntry?.title ?? "\(tab.client.title) · \(tab.model)"
        let badge: (String, Color)? = {
            if let dot {
                switch dot {
                case .approval: return ("待审批", palette.color("peach"))
                case .failed: return ("失败", palette.color("red"))
                case .unread: return ("新回复", palette.color("accent"))
                case .running, .ended: break
                }
            }
            if tab.id == model.restoringTabID { return ("核对中", palette.color("accent")) }
            return nil
        }()
        let routeTag = node.isFork ? forkRouteTag(sourceProfile: node.forkSourceProfile, currentProfile: profile) : nil
        let subtitle: String? = {
            if activity?.remote == true { return "移动端控制 · \(profile)" }
            if let routeTag { return routeTag }
            if session == nil && tab.sshHost != nil { return "重连 SSH" }
            if session != nil && session?.isRunning == false { return "已结束 · \(profile)" }
            return nil
        }()
        let isReassigned = tab.sshHost == nil && projectID != tab.workspace
        let assignKey = NavigatorProject.threadAssignmentKey(
            ref: tab.reference ?? matchedEntry?.history_ref,
            threadID: tab.thread ?? session?.threadID ?? matchedEntry?.sessionID,
            tabID: tab.id
        )
        let tooltip: String = {
            var lines = [title, "\(tab.client.title) · \(profile) · \(tab.model)"]
            if let src = node.forkSourceTitle, !src.isEmpty {
                let via = routeTag.map { "（\($0)）" } ?? ""
                lines.append("分支自「\(src)」\(via)")
            }
            lines.append(isReassigned ? "原始目录：\(tab.workspace)" : tab.workspace)
            return lines.joined(separator: "\n")
        }()

        let button = Button { model.selectTab(tab.id) } label: {
            rowLayout(
                depth: node.depth,
                nested: node.nestedUnderParent,
                isFork: node.isFork,
                isSelected: isSelected,
                isLive: session != nil,
                dot: dot,
                title: title,
                subtitle: subtitle,
                trailingText: badge?.0 ?? RelativeTimeLabel.format(timestamp: node.updatedAt),
                trailingColor: badge?.1
            )
        }
        .buttonStyle(.plain)
        .help(tooltip)
        .contextMenu {
            if let session, session.sshHost == nil {
                Button("换 API 继续（分支）…") { Task { await model.openForkForSession(session) } }
            }
            if node.isFork {
                Button("跳转到源对话") { model.jumpToForkSource(ref: node.forkSourceRef, sessionID: node.forkSourceID) }
            }
            if isReassigned {
                Button("恢复默认目录归属") {
                    resetThreadAssignment(ref: tab.reference ?? matchedEntry?.history_ref,
                                          threadID: tab.thread ?? session?.threadID ?? matchedEntry?.sessionID,
                                          tabID: tab.id)
                }
            }
            Button("关闭标签", role: .destructive) { model.closeTab(tab.id) }
        }

        return Group {
            if tab.sshHost == nil, let assignKey {
                button.draggable("thread:\(assignKey)\u{1F}\(tab.workspace)") {
                    Text(title).font(.caption).lineLimit(1)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(palette.color("surface0"), in: RoundedRectangle(cornerRadius: 6))
                        .onAppear { draggingKind = "thread" }
                }
            } else {
                button
            }
        }
    }

    private func historyThreadRow(_ entry: LocalHistoryEntry, node: NavigatorThreadNode, projectID: String) -> some View {
        let profile = entry.isGlobal ? "系统全局" : entry.profile_name
        let routeTag = node.isFork ? forkRouteTag(sourceProfile: node.forkSourceProfile, currentProfile: profile) : nil
        let subtitle: String? = routeTag ?? (entry.project_path?.isEmpty == false ? entry.project_path : nil)
        let isReassigned = projectID != entry.workspace
        let assignKey = NavigatorProject.threadAssignmentKey(ref: entry.history_ref, threadID: entry.sessionID)
        let tooltip: String = {
            var lines = [entry.title, "\(entry.clientKind.title) · \(profile) · \(entry.model)"]
            if let src = node.forkSourceTitle, !src.isEmpty {
                let via = routeTag.map { "（\($0)）" } ?? ""
                lines.append("分支自「\(src)」\(via)")
            }
            lines.append(isReassigned ? "原始目录：\(entry.workspace)" : entry.workspace)
            return lines.joined(separator: "\n")
        }()

        let button = Button { model.openNavigatorEntry(entry) } label: {
            rowLayout(
                depth: node.depth,
                nested: node.nestedUnderParent,
                isFork: node.isFork,
                isSelected: false,
                isLive: false,
                dot: nil,
                title: entry.title,
                subtitle: subtitle,
                trailingText: RelativeTimeLabel.format(timestamp: entry.updated_at),
                trailingColor: nil
            )
        }
        .buttonStyle(.plain)
        .help(tooltip)
        .contextMenu {
            Button("用原配置恢复") { model.openNavigatorEntry(entry) }
            Button("换 API 继续（分支）…") { model.openForkForHistory(entry) }
            if node.isFork {
                Button("跳转到源对话") { model.jumpToForkSource(ref: node.forkSourceRef, sessionID: node.forkSourceID) }
            }
            if isReassigned {
                Button("恢复默认目录归属") {
                    resetThreadAssignment(ref: entry.history_ref, threadID: entry.sessionID, tabID: nil)
                }
            }
        }

        return Group {
            if let assignKey {
                button.draggable("thread:\(assignKey)\u{1F}\(entry.workspace)") {
                    Text(entry.title).font(.caption).lineLimit(1)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(palette.color("surface0"), in: RoundedRectangle(cornerRadius: 6))
                        .onAppear { draggingKind = "thread" }
                }
            } else {
                button
            }
        }
    }

    private func rowLayout(
        depth: Int,
        nested: Bool,
        isFork: Bool,
        isSelected: Bool,
        isLive: Bool,
        dot: SessionStatusDotKind?,
        title: String,
        subtitle: String?,
        trailingText: String,
        trailingColor: Color?
    ) -> some View {
        let leadingPad: CGFloat = 14 + CGFloat(depth) * 14
        return HStack(spacing: 7) {
            if nested {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.color("accent").opacity(0.85))
                    .frame(width: 12)
            } else if let dot {
                Circle()
                    .fill(dotColor(dot))
                    .frame(width: 7, height: 7)
                    .frame(width: 12)
            } else if isFork {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.color("accent").opacity(0.85))
                    .frame(width: 12)
            } else {
                Circle()
                    .strokeBorder(palette.color("overlay0").opacity(0.55), lineWidth: 1)
                    .frame(width: 6, height: 6)
                    .frame(width: 12)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12.5, weight: isSelected || isLive ? .medium : .regular))
                    .foregroundStyle(isSelected ? palette.color("text") : isLive ? palette.color("text").opacity(0.92) : palette.color("muted"))
                    .lineLimit(1).truncationMode(.tail)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(isFork ? palette.color("accent").opacity(0.9) : palette.color("muted").opacity(0.85))
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 4)
            if !trailingText.isEmpty {
                if let trailingColor {
                    Text(trailingText)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(trailingColor)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(trailingColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                } else {
                    Text(trailingText)
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(palette.color("overlay1"))
                }
            }
        }
        .padding(.leading, leadingPad).padding(.trailing, 8).padding(.vertical, subtitle == nil ? 5 : 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? palette.color("surface0") : .clear, in: RoundedRectangle(cornerRadius: 7))
        .overlay(alignment: .leading) {
            if nested {
                Rectangle()
                    .fill(palette.color("surface2").opacity(0.75))
                    .frame(width: 1)
                    .padding(.leading, leadingPad - 7)
            }
        }
        .contentShape(Rectangle())
    }
}
