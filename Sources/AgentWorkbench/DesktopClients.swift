import SwiftUI

struct DesktopClient: Decodable, Identifiable, Sendable {
    let id: String
    let source: String
    let path: String?
    let version: String?
    let target: String
    let newer: Bool
    let installable: Bool

    var title: String {
        switch id {
        case "codex": "OpenAI Codex"
        case "claude": "Anthropic Claude Code"
        default: "Google Antigravity"
        }
    }
    var detail: String {
        if source == "missing" { return "未安装 · 可安装 \(target)" }
        let origin = source == "managed" ? "工作台管理" : "系统安装"
        let hint = newer ? " · 可更新至 \(target)" : ""
        return "\(origin) · \(version ?? "版本未知")\(hint)"
    }
}

struct DesktopClientsView: View {
    @Binding var busy: Bool
    @State private var rows: [DesktopClient] = []
    @State private var selected: Set<String> = []
    @State private var confirming = false
    @State private var status = ""
    @State private var checking = false

    private var choices: [DesktopClient] { rows.filter { selected.contains($0.id) && $0.installable } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("本机客户端").font(.headline)
                Spacer()
                Button("刷新状态") { Task { await refresh() } }.disabled(checking || busy)
            }
            Text("勾选需要的客户端，工作台会从官方来源下载并校验。系统安装的版本请通过原渠道更新。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if checking { ProgressView("正在检查本机版本…").controlSize(.small) }
            ForEach(rows) { row in
                HStack(spacing: 10) {
                    Toggle(row.title, isOn: Binding(get: { selected.contains(row.id) }, set: { value in
                        if value { selected.insert(row.id) } else { selected.remove(row.id) }
                    }))
                    .toggleStyle(.checkbox).labelsHidden()
                    .disabled(!row.installable || busy || checking)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.title).fontWeight(.medium)
                        if let path = row.path {
                            Text(path).font(.caption).lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(.secondary).help(path).textSelection(.enabled)
                        }
                    }
                    Spacer()
                    Text(row.detail).font(.callout)
                        .foregroundStyle(row.installable ? Color.accentColor : .secondary)
                }
            }
            if busy { ProgressView().progressViewStyle(.linear) }
            if !status.isEmpty {
                Text(status).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("仅供工作台使用，不修改系统 PATH。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(choices.isEmpty ? "安装或更新所选" : "安装或更新所选 (\(choices.count))") {
                    confirming = true
                }.disabled(choices.isEmpty || checking || busy).buttonStyle(.borderedProminent)
            }
        }
        .task { await refresh() }
        .alert("确认准备所选客户端？", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("确认下载") { Task { await install(choices) } }
        } message: {
            Text(choices.map { "\($0.title) \($0.target)" }.joined(separator: "\n") +
                 "\n下载可能需要数百 MB。完成后供新会话使用，现有任务继续运行。使用时仍需登录或配置自己的调用 Key。")
        }
    }

    private func refresh() async {
        guard !checking && !busy else { return }
        checking = true
        defer { checking = false }
        selected = []
        status = ""
        do { rows = try await BackendClient().desktopClients() }
        catch { rows = []; status = error.localizedDescription }
    }

    private func install(_ clients: [DesktopClient]) async {
        guard !busy && !clients.isEmpty else { return }
        busy = true
        defer { busy = false }
        var messages: [String] = []
        for (index, client) in clients.enumerated() {
            status = "正在下载并校验 \(client.title)…（\(index + 1)/\(clients.count)）"
            do {
                rows = try await BackendClient().desktopClients(install: client.id)
                selected.remove(client.id)
                messages.append("\(client.title) 已就绪")
            } catch {
                messages.append("\(client.title) · \(error.localizedDescription)")
            }
        }
        status = messages.joined(separator: "\n")
    }
}
