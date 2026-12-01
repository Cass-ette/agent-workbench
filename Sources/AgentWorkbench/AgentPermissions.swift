import SwiftUI

func agentNetworkEnvironment(_ source: [String: String]) -> [String] {
    let proxyNames = ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"]
    var environment = source.filter { proxyNames.contains($0.key) }
    let bypass = ["127.0.0.1", "localhost", "::1"] + ["NO_PROXY", "no_proxy"].flatMap {
        (source[$0] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    var seen = Set<String>()
    let value = bypass.filter { seen.insert($0).inserted }.joined(separator: ",")
    environment["NO_PROXY"] = value
    environment["no_proxy"] = value
    return environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
}

enum AgentPermissionMode: String, Codable, CaseIterable {
    case restricted, standard, full, dangerous

    func label(for client: ClientKind) -> String {
        if client == .agy {
            switch self {
            case .restricted: return "Antigravity 原生审批 · 终端沙箱"
            case .dangerous: return "跳过审批 · 无沙箱（危险）"
            default: return "Antigravity 原生审批"
            }
        }
        if client == .claude { return self == .full || self == .dangerous ? "跳过工具确认" : "标准审批" }
        switch self {
        case .restricted: return "项目内写入 · 限制联网"
        case .standard: return "项目内写入 · 允许联网"
        case .full: return "完整访问 · 按需审批"
        case .dangerous: return "跳过审批 · 无沙箱（危险）"
        }
    }
}

struct AgentPermissions: Codable, Equatable {
    var codex: AgentPermissionMode = .standard
    var claude: AgentPermissionMode = .standard
    var agy: AgentPermissionMode? = nil // Older installations only recorded Codex and Claude.
    var bypassAll: Bool? = nil // Missing in older per-client settings.
    static let storageKey = "agentPermissions.v1"

    private func storedMode(for client: ClientKind) -> AgentPermissionMode {
        switch client {
        case .codex: return codex
        case .claude: return claude
        case .agy: return agy ?? .standard
        }
    }

    func normalMode(for client: ClientKind) -> AgentPermissionMode {
        let mode = storedMode(for: client)
        return mode == .dangerous ? .standard : mode
    }

    func mode(for client: ClientKind) -> AgentPermissionMode {
        guard let bypassAll else { return storedMode(for: client) }
        return bypassAll ? .dangerous : normalMode(for: client)
    }

    var allDangerous: Bool {
        ClientKind.allCases.allSatisfy { mode(for: $0) == .dangerous }
    }

    var hasMixedLegacyModes: Bool {
        bypassAll == nil && !allDangerous && ClientKind.allCases.contains { mode(for: $0) == .dangerous }
    }

    static func load() -> Self? {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let settings = try? JSONDecoder().decode(Self.self, from: data),
              settings.claude != .restricted else { return nil }
        return settings
    }
}

struct AgentPermissionsSheet: View {
    @ObservedObject var model: ManagerModel
    @State private var confirmed = false
    @State private var dangerous: Bool
    @State private var safeCodex: AgentPermissionMode
    @State private var safeClaude: AgentPermissionMode
    @State private var agyMode: AgentPermissionMode
    @State private var systemPermissionMessage = ""

    init(model: ManagerModel) {
        self.model = model
        let current = model.agentPermissions ?? AgentPermissions()
        _dangerous = State(initialValue: current.allDangerous)
        _safeCodex = State(initialValue: current.normalMode(for: .codex))
        _safeClaude = State(initialValue: current.normalMode(for: .claude))
        _agyMode = State(initialValue: current.normalMode(for: .agy))
    }

    private var needsConfirmation: Bool {
        (safeCodex == .full && model.agentPermissions?.codex != .full)
            || (safeClaude == .full && model.agentPermissions?.claude != .full)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Agent 权限设置").font(.title2.weight(.semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("危险模式统一应用于 Codex、Claude 和 Antigravity。关闭后，各客户端使用下方的权限设置。")
                    if model.agentPermissions?.hasMixedLegacyModes == true {
                        Text("旧版只对部分客户端开启了危险模式。保存时，三个客户端将一起使用这里选择的设置。")
                            .foregroundStyle(.secondary)
                    }
                    Toggle(isOn: $dangerous) {
                        Label("所有客户端：跳过命令审批并关闭沙箱限制", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                    .tint(.red)
                    Text("高风险：命令直接执行且不受沙箱隔离，范围为当前账号可访问的数据。只影响之后启动的工作台会话；系统 CLI 保持原设置。")
                        .foregroundStyle(.red)
                    Picker("Codex 权限", selection: $safeCodex) {
                        Text("项目内写入，允许联网（推荐）").tag(AgentPermissionMode.standard)
                        Text("项目内写入，限制联网").tag(AgentPermissionMode.restricted)
                        Text("完整访问，保留按需审批").tag(AgentPermissionMode.full)
                    }
                    .disabled(dangerous)
                    Text("项目模式保留文件沙箱，项目外写入等操作由 Codex 按需申请。完整访问关闭这层沙箱，普通命令可能直接操作项目外文件，并非逐条确认。")
                        .foregroundStyle(.secondary)
                    Picker("Claude 权限", selection: $safeClaude) {
                        Text("标准审批（推荐）").tag(AgentPermissionMode.standard)
                        Text("跳过工具权限确认").tag(AgentPermissionMode.full)
                    }
                    .disabled(dangerous)
                    Text("标准模式按 Claude 自己的规则确认命令、联网与文件操作；它与 Codex 的文件沙箱不同。跳过确认会允许工具直接执行。")
                        .foregroundStyle(.secondary)
                    Picker("Antigravity 权限", selection: $agyMode) {
                        Text("原生审批（推荐）").tag(AgentPermissionMode.standard)
                        Text("原生审批，启用终端沙箱").tag(AgentPermissionMode.restricted)
                    }
                    .disabled(dangerous)
                    Text("原生审批按 agy 的规则处理工具请求。终端沙箱额外限制命令执行。")
                        .foregroundStyle(.secondary)
                    if needsConfirmation && !dangerous {
                        Toggle("我确认启用上述高权限，理解它可访问当前账号可读写的项目外文件。", isOn: $confirmed)
                            .foregroundStyle(.orange)
                    }
                    Text("这里的设置只影响之后新建、恢复和分支的工作台会话。已经运行的终端沿用启动时的权限参数。系统 CLI 沿用外部设置；macOS 隐私目录、屏幕录制和辅助功能仍由系统单独授权。")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("权限来源").font(.headline)
                        Text("工作台设置控制 CLI 是否询问命令。系统设置控制屏幕录制和辅助功能。模型或 MCP 自己的工具确认属于第三层，工作台不能用前两项替它批准。若系统设置里的工作台开关已开，而这里仍显示未授权，请先关闭该开关，再重新打开并重启工作台，让 macOS 为当前版本重新登记权限。")
                            .foregroundStyle(.secondary)
                        HStack {
                            let screenReady = model.screenCaptureAuthorized && model.screenCaptureAvailable != false
                            Label(screenReady ? "屏幕录制可用" : model.screenCaptureAuthorized ? "系统已授权，实际截图不可用" : "屏幕录制未授权",
                                  systemImage: screenReady ? "checkmark.circle.fill" : "exclamationmark.circle")
                                .foregroundStyle(screenReady ? .green : .orange)
                            Label(model.accessibilityAuthorized ? "辅助功能已授权" : "辅助功能未授权",
                                  systemImage: model.accessibilityAuthorized ? "checkmark.circle.fill" : "exclamationmark.circle")
                                .foregroundStyle(model.accessibilityAuthorized ? .green : .orange)
                        }
                        HStack {
                            Button("打开屏幕录制设置") {
                                if !model.openScreenCaptureSettings() {
                                    systemPermissionMessage = "无法打开系统设置。请前往‘系统设置 → 隐私与安全性 → 屏幕录制’。"
                                }
                            }
                            Button("打开辅助功能设置") {
                                if !model.openAccessibilitySettings() {
                                    systemPermissionMessage = "无法打开系统设置。请前往‘系统设置 → 隐私与安全性 → 辅助功能’。"
                                }
                            }
                            Button("刷新状态") { model.refreshSystemPermissionStatus() }
                        }
                        if !systemPermissionMessage.isEmpty {
                            Text(systemPermissionMessage)
                                .foregroundStyle(.orange)
                                .textSelection(.enabled)
                        }
                    }
                    Link("权限与工具接入说明（浏览器、技能、MCP）",
                         destination: URL(string: "https://github.com/Cass-ette/agent-workbench/blob/main/docs/agent-permissions.zh-CN.md")!)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("取消") { model.isAgentPermissionsPresented = false }
                Button("保存权限设置") {
                    model.saveAgentPermissions(AgentPermissions(codex: safeCodex, claude: safeClaude,
                                                               agy: agyMode, bypassAll: dangerous))
                }
                .buttonStyle(.borderedProminent)
                .disabled(needsConfirmation && !dangerous && !confirmed)
            }
        }
        .font(.system(size: 13))
        .padding(24)
        .frame(width: 560, height: min(740, (NSScreen.main?.visibleFrame.height ?? 800) - 60))
        .onChange(of: dangerous) { _, _ in confirmed = false }
        .onChange(of: agyMode) { _, _ in confirmed = false }
        .onChange(of: safeCodex) { _, _ in confirmed = false }
        .onChange(of: safeClaude) { _, _ in confirmed = false }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshSystemPermissionStatus()
        }
    }
}
