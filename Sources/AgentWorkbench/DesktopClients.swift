import SwiftUI

struct DesktopClient: Decodable, Identifiable, Sendable {
    let id: String
    let source: String
    let path: String?
    let version: String?
    let target: String
    let size: Int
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
        if source == "missing" { return "未安装 · \(target) · \(ClientInstallProgress.mb(size)) MB" }
        let origin = source == "managed" ? "工作台管理" : "系统安装"
        let hint = newer ? " · 可更新至 \(target)" + (installable ? " · \(ClientInstallProgress.mb(size)) MB" : "") : ""
        return "\(origin) · \(version ?? "版本未知")\(hint)"
    }
}

typealias ClientProgressHandler = @MainActor @Sendable (ClientInstallProgress) -> Void

struct ClientInstallProgress: Decodable, Sendable {
    enum Stage: String, Decodable, Sendable {
        case waiting, checking, connecting, downloading, verifying, unpacking, validating, activating, ready
    }
    let stage: Stage
    var received = 0
    var attempt = 1

    static func mb(_ bytes: Int) -> String { String(format: "%.1f", Double(bytes) / 1_000_000) }

    func label(total: Int) -> String {
        let retry = attempt > 1 ? "重试 \(attempt - 1)/2 · " : ""
        switch stage {
        case .waiting: return "等待安装"
        case .checking: return "检查本机版本…"
        case .connecting: return retry + (received > 0 ? "从 \(Self.mb(received)) MB 续传…" : "正在连接官方源…")
        case .downloading:
            return retry + "下载中 \(min(received * 100 / total, 100))% · \(Self.mb(received)) / \(Self.mb(total)) MB"
        case .verifying: return "校验 SHA-512…"
        case .unpacking: return "解压安装包…"
        case .validating: return "验证客户端版本…"
        case .activating: return "启用新版本…"
        case .ready: return "已就绪"
        }
    }

    // The backend writes one JSON object per event, then the usual inventory array.
    static func read(_ handle: FileHandle, report: ClientProgressHandler) async -> Data {
        var buffer = Data()
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { return buffer }
            buffer.append(chunk)
            while let end = buffer.firstIndex(of: 10) {
                if buffer.first == UInt8(ascii: "[") {
                    buffer.append(handle.readDataToEndOfFile())
                    return buffer
                }
                if let event = try? JSONDecoder().decode(Self.self, from: buffer[..<end]) {
                    await report(event)
                }
                buffer.removeSubrange(...end)
            }
        }
    }
}

struct DesktopClientsView: View {
    @Binding var busy: Bool
    @State private var rows: [DesktopClient] = []
    @State private var selected: Set<String> = []
    @State private var confirming = false
    @State private var status = ""
    @State private var checking = false
    @State private var progress: [String: ClientInstallProgress] = [:]
    @State private var failures: [String: String] = [:]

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
                VStack(alignment: .leading, spacing: 5) {
                    clientRow(row)
                    if let error = failures[row.id] {
                        Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let step = progress[row.id] {
                        HStack {
                            Text(step.label(total: row.size)).font(.caption).monospacedDigit()
                            if step.stage == .downloading || (step.stage == .connecting && step.received > 0) {
                                ProgressView(value: Double(step.received), total: Double(row.size))
                            } else if step.stage != .ready && step.stage != .waiting {
                                ProgressView().controlSize(.small)
                            }
                        }
                        .foregroundStyle(step.stage == .ready ? Color.green : Color.secondary)
                    }
                }
            }
            if !status.isEmpty {
                Text(status).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("仅供工作台使用，不修改系统 PATH。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(actionTitle) { confirming = true }
                    .disabled(choices.isEmpty || checking || busy).buttonStyle(.borderedProminent)
            }
        }
        .task { await refresh() }
        .alert("确认准备所选客户端？", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("确认下载") { Task { await install(choices) } }
        } message: {
            Text(choices.map { "\($0.title) \($0.target)" }.joined(separator: "\n") +
                 "\n共 \(ClientInstallProgress.mb(choices.reduce(0) { $0 + $1.size })) MB。完成后供新会话使用，现有任务继续运行。使用时仍需登录或配置自己的调用 Key。")
        }
    }

    private var actionTitle: String {
        if choices.isEmpty { return "安装或更新所选" }
        let title = choices.allSatisfy { failures[$0.id] != nil } ? "重试所选" : "安装或更新所选"
        return "\(title) (\(choices.count))"
    }

    private func clientRow(_ row: DesktopClient) -> some View {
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

    private func refresh() async {
        guard !checking && !busy else { return }
        checking = true
        defer { checking = false }
        selected = []
        status = ""
        progress = [:]
        failures = [:]
        do { rows = try await BackendClient().desktopClients() }
        catch { rows = []; status = error.localizedDescription }
    }

    private func install(_ clients: [DesktopClient]) async {
        guard !busy && !clients.isEmpty else { return }
        busy = true
        defer { busy = false }
        for client in clients {
            failures[client.id] = nil
            progress[client.id] = .init(stage: .waiting)
        }
        for (index, client) in clients.enumerated() {
            status = "正在安装 \(client.title)（\(index + 1)/\(clients.count)）"
            progress[client.id] = .init(stage: .checking)
            do {
                rows = try await BackendClient().desktopClients(install: client.id) { step in
                    progress[client.id] = step
                }
                selected.remove(client.id)
                progress[client.id] = .init(stage: .ready)
            } catch {
                let stage = progress[client.id]?.label(total: client.size) ?? ""
                failures[client.id] = "安装失败 · \(stage) · \(error.localizedDescription)"
            }
        }
        status = failures.isEmpty ? "" : "安装失败的客户端可单独勾选重试。"
    }
}
