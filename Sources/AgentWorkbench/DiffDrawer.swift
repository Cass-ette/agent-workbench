import AppKit
import SwiftUI

struct DiffDrawer: View {
    let workspace: String
    let status: GitStatusSnapshot
    let isLoading: Bool
    let onRefresh: () -> Void
    let onClose: () -> Void
    let onUseWorkspace: (String) -> Void

    @Environment(\.workbenchPalette) private var palette
    @State private var tab = 0 // 0 = changes, 1 = worktrees
    @State private var selectedPath = ""
    @State private var diffData: GitFileDiff?
    @State private var diffLoading = false
    @State private var diffError = ""
    @State private var revertCandidate: GitFileChange?
    @State private var worktrees: [GitWorktree] = []
    @State private var wtLoading = false
    @State private var wtName = ""
    @State private var wtBusy = false
    @State private var wtError = ""
    @State private var removeCandidate: GitWorktree?

    private var selectedFile: GitFileChange? {
        status.files.first { $0.path == selectedPath } ?? status.files.first
    }

    private func statusBadge(_ status: String) -> (String, SwiftUI.Color) {
        switch status {
        case "added", "untracked": return (status == "added" ? "A" : "U", palette.color("green"))
        case "deleted": return ("D", palette.color("red"))
        case "renamed": return ("R", palette.color("accent"))
        case "conflict": return ("!", palette.color("red"))
        default: return ("M", palette.color("peach"))
        }
    }

    private func loadDiff() async {
        guard let file = selectedFile else { diffData = nil; diffError = ""; return }
        diffLoading = true
        diffError = ""
        let path = file.path
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try GitWorkspace.fileDiff(workspace: workspace, path: path)
            }.value
            guard selectedFile?.path == path else { return }
            diffData = result
        } catch {
            guard selectedFile?.path == path else { return }
            diffError = error.localizedDescription
        }
        diffLoading = false
    }

    private func loadWorktrees() async {
        wtLoading = true
        wtError = ""
        do {
            worktrees = try await Task.detached(priority: .userInitiated) {
                try GitWorkspace.listWorktrees(workspace: workspace)
            }.value
        } catch {
            wtError = error.localizedDescription
        }
        wtLoading = false
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass").foregroundStyle(palette.color("accent"))
                Text(status.isRepo ? status.branch : "变更审阅")
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                if status.isWorktree {
                    Text("Worktree").font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
                        .background(palette.color("accent").opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                }
                Spacer()
                Button {
                    onRefresh()
                    if tab == 1 { Task { await loadWorktrees() } }
                } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).disabled(isLoading).help("刷新变更")
                Button(action: onClose) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("关闭变更审阅")
            }
            .padding(.horizontal, 12).frame(height: 42).background(palette.color("mantle"))
            Divider()

            Picker("视图", selection: $tab) {
                Text("变更 (\(status.files.count))").tag(0)
                Text("Worktree").tag(1)
            }
            .labelsHidden().pickerStyle(.segmented).padding(10)

            if !status.isRepo {
                ContentUnavailableView("非 Git 仓库", systemImage: "folder",
                                       description: Text("当前目录不是 Git 仓库，无法查看文件改动或创建 Worktree。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if tab == 0 {
                changesView
            } else {
                worktreesView
            }
        }
        .frame(minWidth: 320, idealWidth: 380, maxWidth: 520)
        .background(palette.color("base"))
        .task(id: "\(workspace)|\(selectedFile?.path ?? "")|\(status.totalAdded)|\(status.totalRemoved)") {
            await loadDiff()
        }
        .task(id: tab == 1 ? workspace : "") {
            if tab == 1 { await loadWorktrees() }
        }
        .confirmationDialog("撤销文件改动？",
                            isPresented: Binding(get: { revertCandidate != nil }, set: { if !$0 { revertCandidate = nil } }),
                            titleVisibility: .visible) {
            if let file = revertCandidate {
                Button(file.status == "untracked" ? "删除「\(file.path)」" : "撤销「\(file.path)」", role: .destructive) {
                    revertCandidate = nil
                    Task {
                        do {
                            try await Task.detached(priority: .userInitiated) {
                                try GitWorkspace.revertFile(workspace: workspace, path: file.path, untracked: file.status == "untracked")
                            }.value
                            onRefresh()
                        } catch { diffError = error.localizedDescription }
                    }
                }
            }
            Button("取消", role: .cancel) { revertCandidate = nil }
        } message: {
            Text("此操作不可撤销。")
        }
        .confirmationDialog("移除 Worktree？",
                            isPresented: Binding(get: { removeCandidate != nil }, set: { if !$0 { removeCandidate = nil } }),
                            titleVisibility: .visible) {
            if let item = removeCandidate {
                Button("移除 \(item.branch)", role: .destructive) {
                    removeCandidate = nil
                    wtBusy = true
                    Task {
                        defer { wtBusy = false }
                        do {
                            try await Task.detached(priority: .userInitiated) {
                                try GitWorkspace.removeWorktree(workspace: workspace, targetPath: item.path)
                            }.value
                            await loadWorktrees()
                        } catch { wtError = error.localizedDescription }
                    }
                }
            }
            Button("取消", role: .cancel) { removeCandidate = nil }
        } message: {
            if let item = removeCandidate { Text(item.path) }
        }
    }

    private var changesView: some View {
        VStack(spacing: 0) {
            if status.files.isEmpty {
                ContentUnavailableView("工作区干净", systemImage: "checkmark.circle",
                                       description: Text("暂无未提交改动"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(status.files) { file in
                            let (letter, color) = statusBadge(file.status)
                            let selected = selectedFile?.path == file.path
                            Button { selectedPath = file.path } label: {
                                HStack(spacing: 7) {
                                    Text(letter).font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundStyle(color).frame(width: 14)
                                    Text(file.path).font(.system(size: 12, design: .monospaced))
                                        .lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    if file.added > 0 {
                                        Text("+\(file.added)").font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.color("green"))
                                    }
                                    if file.removed > 0 {
                                        Text("-\(file.removed)").font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.color("red"))
                                    }
                                }
                                .padding(.horizontal, 8).padding(.vertical, 5)
                                .background(selected ? palette.color("surface0") : .clear, in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }.padding(.horizontal, 8).padding(.bottom, 8)
                }.frame(maxHeight: 200)
                Divider()

                if let file = selectedFile {
                    HStack(spacing: 6) {
                        Text(file.path).font(.system(size: 11, design: .monospaced))
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(file.path, forType: .string)
                        } label: { Image(systemName: "doc.on.doc") }
                            .buttonStyle(.borderless).help("复制相对路径")
                        Button {
                            let url = URL(fileURLWithPath: status.root).appendingPathComponent(file.path)
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } label: { Image(systemName: "folder") }
                            .buttonStyle(.borderless).help("在访达中显示")
                        Button { revertCandidate = file } label: { Image(systemName: "arrow.uturn.backward") }
                            .buttonStyle(.borderless).foregroundStyle(palette.color("red")).help("撤销该文件改动")
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6).background(palette.color("mantle"))
                    Divider()

                    if !diffError.isEmpty {
                        Text(diffError).font(.caption).foregroundStyle(palette.color("red")).padding(10)
                    }
                    if diffLoading {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if diffData?.binary == true {
                        Text("二进制文件，暂不预览文本 Diff。").font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let text = diffData?.diff, !text.isEmpty {
                        ScrollView([.vertical, .horizontal]) {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, line in
                                    let s = String(line)
                                    let fg: SwiftUI.Color = s.hasPrefix("@@") ? palette.color("accent")
                                        : s.hasPrefix("+") && !s.hasPrefix("+++") ? palette.color("green")
                                        : s.hasPrefix("-") && !s.hasPrefix("---") ? palette.color("red")
                                        : palette.color("text")
                                    let bg: SwiftUI.Color = s.hasPrefix("+") && !s.hasPrefix("+++") ? palette.color("green").opacity(0.1)
                                        : s.hasPrefix("-") && !s.hasPrefix("---") ? palette.color("red").opacity(0.1)
                                        : .clear
                                    Text(verbatim: s.isEmpty ? " " : s)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(fg)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 10)
                                        .background(bg)
                                }
                            }.padding(.vertical, 6).textSelection(.enabled)
                        }
                    } else {
                        Text(diffData?.truncated == true ? "文件过大，已跳过文本预览。" : "无文本差异。")
                            .font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
    }

    private var worktreesView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                TextField("如 fix-auth（新建 wt/fix-auth）", text: $wtName)
                    .textFieldStyle(.roundedBorder)
                    .disabled(wtBusy)
                Button("创建并切换") {
                    let clean = wtName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !clean.isEmpty, !wtBusy else { return }
                    wtBusy = true; wtError = ""
                    Task {
                        defer { wtBusy = false }
                        do {
                            let created = try await Task.detached(priority: .userInitiated) {
                                try GitWorkspace.createWorktree(workspace: workspace, name: clean)
                            }.value
                            wtName = ""
                            await loadWorktrees()
                            onUseWorkspace(created.path)
                        } catch { wtError = error.localizedDescription }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(wtBusy || wtName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if !wtError.isEmpty {
                Text(wtError).font(.caption).foregroundStyle(palette.color("red"))
            }
            if wtLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(worktrees) { item in
                            HStack(spacing: 8) {
                                Button { onUseWorkspace(item.path) } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "arrow.triangle.branch").foregroundStyle(palette.color("accent"))
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.branch + (item.isMain ? "（主仓库）" : "") + (item.isCurrent ? " · 当前" : ""))
                                                .font(.callout.weight(.medium)).lineLimit(1)
                                            Text(item.path).font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                        }
                                        Spacer(minLength: 0)
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                if item.dirty {
                                    Text("有改动").font(.caption2).foregroundStyle(palette.color("peach"))
                                }
                                if !item.isMain {
                                    Button { removeCandidate = item } label: { Image(systemName: "trash") }
                                        .buttonStyle(.borderless).foregroundStyle(palette.color("red")).disabled(wtBusy)
                                        .help("移除 Worktree")
                                }
                            }
                            .padding(8)
                            .background(item.isCurrent ? palette.color("surface0") : palette.color("mantle"),
                                        in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
        }
        .padding(10)
    }
}
