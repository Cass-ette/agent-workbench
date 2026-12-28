import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation

enum SystemPrivacyPane: String, CaseIterable {
    case screenCapture = "Privacy_ScreenCapture"
    case accessibility = "Privacy_Accessibility"

    /// macOS Ventura and later expose these panes through the Privacy &
    /// Security settings extension. Keep the pre-Ventura URL as a fallback
    /// for older supported systems. The Login Items extension is a separate
    /// pane and must not be used for either permission.
    var settingsURLs: [URL] {
        [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(rawValue)",
            "x-apple.systempreferences:com.apple.preference.security?\(rawValue)"
        ].compactMap(URL.init(string:))
    }
}

struct KeyProfile: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
    let gateway: String?
    var model_catalog_url: String? = nil
}

struct LastLaunch: Decodable {
    let client: String?
    let profile_id: String
    let model: String
    let workspace: String
    let session_mode: String
}

private struct GatewayState: Decodable {
    let gateway: String
    let profiles: [KeyProfile]
    var routes: [RouteConfig]? = nil
    let last_launch: LastLaunch?
    let workspaces: [String]
}

private struct ScreenCaptureProbe: Decodable {
    let available: Bool
    let message: String
}

struct ModelResponse: Decodable, Sendable {
    let models: [String]
    let gateway: String?
    var catalog_notice: String? = nil
    var effort_levels: [String: [String]]? = nil
}

struct LocalHistoryEntry: Decodable, Identifiable, Equatable {
    let sessionID: String
    let history_ref: String
    let client: String
    var title: String
    let workspace: String
    let model: String
    let configured_model: String?
    let profile_id: String
    let profile_name: String
    let gateway: String
    let updated_at: Int
    let scope: String?
    let preview: String?
    var project_id: String? = nil
    var project_path: String? = nil
    var custom_title: Bool? = nil
    var archived: Bool? = nil

    var agy_protocol: String? = nil
    var agy_idle: Bool? = nil
    var fork_source_ref: String? = nil
    var fork_source_id: String? = nil
    var fork_source_title: String? = nil
    var fork_source_profile: String? = nil
    var fork_source_model: String? = nil

    enum CodingKeys: String, CodingKey {
        case agy_protocol, agy_idle
        case fork_source_ref, fork_source_id, fork_source_title, fork_source_profile, fork_source_model
        case sessionID = "id"
        case history_ref, client, title, workspace, model, configured_model, profile_id, profile_name, gateway, updated_at, scope, preview, archived, project_id, project_path, custom_title
    }

    var isFork: Bool {
        !(fork_source_ref ?? "").isEmpty || !(fork_source_id ?? "").isEmpty || !(fork_source_title ?? "").isEmpty
    }

    var id: String { history_ref }
    var clientKind: ClientKind { ClientKind(rawValue: client) ?? .claude }
    var isGlobal: Bool { scope == "global" }
    var isArchived: Bool { archived ?? false }
    var updatedDate: Date { Date(timeIntervalSince1970: TimeInterval(updated_at)) }
}

struct HistoryProject: Decodable, Identifiable, Equatable {
    let id: String
    var name: String
    let parent_id: String?
    let path: String
    let archived: Bool
    let parent_archived: Bool
}

private struct HistoryListResponse: Decodable {
    var warnings: [String]?
    let sessions: [LocalHistoryEntry]
}

private struct HistoryProjectsResponse: Decodable { let projects: [HistoryProject] }

struct UsageUnitPrice: Decodable, Equatable, Hashable {
    let model: String
    let currency: String
    let unit: String
    let charges: [String: Double]
}

struct UsagePoint: Decodable, Equatable, Identifiable {
    let date: String
    var model: String? = nil
    let input_tokens: Int?
    let output_tokens: Int?
    let cached_input_tokens: Int?
    let cache_creation_input_tokens: Int?
    let reasoning_output_tokens: Int?
    let estimated_cost: Double?
    let unpriced_records: Int?
    var unit_prices: [UsageUnitPrice]? = nil
    var record_id: String? = nil
    var timestamp: String? = nil
    var session_id: String? = nil
    var client: String? = nil
    var project_path: String? = nil
    var profile_id: String? = nil
    var profile_name: String? = nil
    var id: String { record_id ?? date + ":" + (model ?? "") }
}

struct UsageSession: Decodable, Identifiable, Equatable {
    let id: String
    let client: String
    let model: String
    let workspace: String
    let input_tokens: Int?
    let output_tokens: Int?
    let cached_input_tokens: Int?
    let cache_creation_input_tokens: Int?
    let reasoning_output_tokens: Int?
    let estimated_cost: Double?
    let estimated_cost_upper: Double?
    let pricing_note: String?
    let cost_source: String?
    var timeline: [UsagePoint]? = nil
    var usage_records: [UsagePoint]? = nil
    var profile_id: String? = nil
    var profile_name: String? = nil

    var costLabel: String { usageCostLabel(estimated_cost, upper: estimated_cost_upper, label: cost_source?.contains("rates") == true ? "按上游单价计算" : "上游报告费用") }
}

struct UsageSnapshot: Decodable, Equatable {
    let inputTokens: Int?
    let outputTokens: Int?
    let cachedInputTokens: Int?
    let cacheCreationInputTokens: Int?
    let reasoningOutputTokens: Int?
    let requests: Int
    let bySource: [String: Int]
    let pricingStatus: String
    let estimatedCost: Double?
    var estimatedCostUpper: Double? = nil
    var pricedSessions: Int? = nil
    var unpricedSessions: Int? = nil
    var pricingNotice: String? = nil
    let sessions: [UsageSession]
    let unreadableFiles: Int

    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case cachedInputTokens = "cached_input_tokens"
        case cacheCreationInputTokens = "cache_creation_input_tokens"
        case reasoningOutputTokens = "reasoning_output_tokens"
        case requests
        case bySource = "by_source"
        case pricingStatus = "pricing_status"
        case estimatedCost = "estimated_cost"
        case estimatedCostUpper = "estimated_cost_upper"
        case pricedSessions = "priced_sessions"
        case unpricedSessions = "unpriced_sessions"
        case pricingNotice = "pricing_notice"
        case sessions
        case unreadableFiles = "unreadable_files"
    }

    static let empty = UsageSnapshot(inputTokens: nil, outputTokens: nil,
                                     cachedInputTokens: nil, cacheCreationInputTokens: nil,
                                     reasoningOutputTokens: nil, requests: 0,
                                     bySource: [:], pricingStatus: "unavailable",
                                     estimatedCost: nil, sessions: [], unreadableFiles: 0)

    var costLabel: String {
        return usageCostLabel(estimatedCost, upper: estimatedCostUpper, label: pricingStatus.contains("partial") ? "已提供部分费用" : pricingStatus.contains("rates") ? "按上游单价计算" : "上游报告费用")
    }
}

func usageCount(_ value: Int?) -> String { value.map { $0.formatted() } ?? "—" }

func usageCostLabel(_ cost: Double?, upper: Double?, label: String) -> String {
    guard let cost else { return "费用未提供" }
    if let upper, upper > cost + 0.00000001 { return String(format: "%@ $%.4f–$%.4f", label, cost, upper) }
    if cost > 0 && cost < 0.0001 { return label + " <$0.0001" }
    return String(format: "%@ $%.4f", label, cost)
}

private struct AddedProfile: Decodable {
    let id: String
    let name: String
    let gateway: String
    let model_count: Int
    let models: [String]
    let catalog_notice: String?
    let effort_levels: [String: [String]]?
}

private struct RemovedProfile: Decodable {
    let id: String
    let name: String
    let removed: Bool
}

private struct GatewayUpdateResponse: Decodable {
    let gateway: String
    let model_catalog_url: String?
    let name: String?
    let models: [String]?
    let catalog_notice: String?
    let effort_levels: [String: [String]]?
}

enum SessionMode: String, CaseIterable, Identifiable {
    case new
    case `continue`
    case resume

    var id: String { rawValue }

    var title: String {
        switch self {
        case .new: "新会话"
        case .continue: "恢复最近对话"
        case .resume: "从历史创建分支"
        }
    }

    var compactTitle: String {
        switch self {
        case .new: "新会话"
        case .continue: "恢复最近对话"
        case .resume: "创建分支"
        }
    }
}

enum ClientKind: String, CaseIterable, Identifiable, Codable {
    case claude
    case codex
    case agy

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .agy: "Antigravity"
        }
    }
}

enum LaunchScope: String, CaseIterable, Identifiable {
    case workbench
    case official
    case system

    var id: String { rawValue }

    static let sharedKey = "launch.scope.shared"

    static func restore(from defaults: UserDefaults, client: ClientKind) -> Self {
        if let value = defaults.string(forKey: sharedKey).flatMap(Self.init(rawValue:)) {
            return value == .official && client != .codex ? .workbench : value
        }
        let legacyKey = client == .agy ? "agy.scope" : "launch.scope"
        let value = defaults.string(forKey: legacyKey).flatMap(Self.init(rawValue:)) ?? (client == .agy ? .system : .workbench)
        defaults.set(value.rawValue, forKey: sharedKey)
        return value
    }

    var title: String {
        switch self {
        case .workbench: "工作台配置"
        case .official: "官方账号"
        case .system: "系统 CLI"
        }
    }
}

enum ModelFilter: String, CaseIterable, Identifiable {
    case all
    case favorites
    case codingNames
    case visionNames
    case imageNames

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部"
        case .favorites: "收藏"
        case .codingNames: "编程名候选"
        case .visionNames: "视觉名候选"
        case .imageNames: "图像生成名候选"
        }
    }
}

private struct BackendError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

enum CodexResumeCommand {
    static func make(python: String, script: String, entry: LocalHistoryEntry, terminalPID: Int32?) throws -> String {
        guard entry.clientKind == .codex, UUID(uuidString: entry.sessionID)?.uuidString.lowercased() == entry.sessionID,
              entry.history_ref.utf8.count == 32, entry.history_ref.allSatisfy(\.isHexDigit),
              [script, python].allSatisfy({ $0.hasPrefix("/") && $0.rangeOfCharacter(from: .controlCharacters) == nil })
        else { throw BackendError(message: "无法确认这条 Codex 记录，未复制命令。") }
        // Neither the project path nor any launch environment data belongs in shell history.
        var command = "\(shellQuote(python)) -I \(shellQuote(script)) codex-open --session-id \(entry.sessionID) --history-ref \(entry.history_ref)"
        if entry.isGlobal { command += " --system-history" }
        else if let terminalPID, terminalPID > 1 { command += " --terminal-pid \(terminalPID)" }
        return command
    }
}

struct TerminalLaunchSpec: Equatable {
    let id = UUID()
    let executable: String
    let arguments: [String]
    let workspace: String
    let environment: [String]
}

@MainActor
final class TerminalSession: ObservableObject, Identifiable {
    let id: UUID
    let client: ClientKind
    let profileID: String
    let profileName: String
    let model: String
    let workspace: String
    let sessionMode: SessionMode
    let gateway: String
    let effortOptions: EffortOptions
    let isGlobal: Bool
    let sshHost: String?
    let sourceHistoryRef: String?
    private(set) var namedHistoryRef: String?
    private(set) var bookmarkTitle: String?
    var threadID: String?
    var observedReference: String?
    var chatBinding: AnyCancellable?
    let forkSourceRef: String?
    let forkSourceID: String?
    let forkSourceTitle: String?
    let forkSourceProfile: String?
    let openedAt = Date()
    private(set) var customTitle: String?
    @Published private(set) var autoTitle: String?
    let permissions: String
    let launchSpec: TerminalLaunchSpec
    let control = EmbeddedTerminalControl()
    let conversation = TerminalConversation()
    let chat: ChatSession?
    @Published private(set) var isRunning = true
    @Published private(set) var exitCode: Int32?

    init(client: ClientKind, profile: KeyProfile?, model: String, workspace: String,
         sessionMode: SessionMode, gateway: String, launchSpec: TerminalLaunchSpec,
         isGlobal: Bool = false, sourceHistoryRef: String? = nil, forkSourceRef: String? = nil,
         forkSourceID: String? = nil, forkSourceTitle: String? = nil, forkSourceProfile: String? = nil,
         customTitle: String? = nil, autoTitle: String? = nil, permissions: String = "系统 CLI 权限",
         interactiveChat: Bool = false, sshHost: String? = nil, effortOptions: EffortOptions? = nil) {
        self.effortOptions = effortOptions ?? EffortOptions(client: client, gateway: gateway, model: model)
        id = launchSpec.id
        self.client = client
        profileID = profile?.id ?? "global"
        profileName = profile?.name ?? "系统全局"
        self.model = model
        self.workspace = workspace
        self.sessionMode = sessionMode
        self.gateway = gateway
        self.isGlobal = isGlobal
        self.sshHost = sshHost
        self.sourceHistoryRef = sourceHistoryRef
        self.namedHistoryRef = sourceHistoryRef
        self.forkSourceRef = forkSourceRef
        self.forkSourceID = forkSourceID
        self.forkSourceTitle = forkSourceTitle
        self.forkSourceProfile = forkSourceProfile
        self.customTitle = customTitle
        self.autoTitle = autoTitle
        self.permissions = permissions
        self.launchSpec = launchSpec
        chat = interactiveChat ? ChatSession(lease: control.replay) : nil
    }

    func setTitle(_ title: String, reference: String?) {
        customTitle = title
        bookmarkTitle = title
        if let reference { namedHistoryRef = reference }
    }

    func setAutoTitle(_ title: String?) {
        guard customTitle == nil, let clean = title?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else { return }
        if autoTitle != clean { autoTitle = clean }
    }

    var title: String { customTitle ?? autoTitle ?? "\(client.title) · \(sshHost ?? (isGlobal ? "系统全局" : model))" + (chat == nil ? "" : " · 对话") }
    var workspaceName: String { URL(fileURLWithPath: workspace).lastPathComponent }

    func owns(_ entry: LocalHistoryEntry) -> Bool {
        guard isRunning, sshHost == nil else { return false }
        if sourceHistoryRef == entry.history_ref { return true }
        if client.rawValue == entry.client, isGlobal == entry.isGlobal, profileID == entry.profile_id {
            if let reference = sourceHistoryRef ?? observedReference { return reference == entry.history_ref }
            if threadID == entry.sessionID, workspace == entry.workspace { return true }
        }
        return chat?.snapshot.thread_id == entry.sessionID && !entry.sessionID.isEmpty &&
            client == entry.clientKind && profileID == entry.profile_id && !entry.isGlobal
    }

    func stop() {
        if let chat { chat.close() } else { control.stop() }
    }

    func processDidExit(_ code: Int32?) {
        exitCode = code
        isRunning = false
    }

    /// Reuse only the launcher's original environment, not the current setup form.
    /// The replacement gets a new tab identifier so old mobile clients cannot write to it.
    func resumedTerminal(history: LocalHistoryEntry, turn: String, mode: AgentPermissionMode) throws -> TerminalSession {
        let official = OfficialCodex.owns(history)
        let args = launchSpec.arguments.drop(while: { $0 == "-I" })
        guard client == .codex, !isGlobal, let chat, chat.terminalBlocker == nil,
              chat.snapshot.finished_turn_id == turn, owns(history), chat.snapshot.thread_id == history.sessionID,
              !history.isArchived, history.profile_id == profileID,
              URL(fileURLWithPath: workspace).resolvingSymlinksInPath().path ==
                URL(fileURLWithPath: history.workspace).resolvingSymlinksInPath().path,
              let script = args.first, args.dropFirst().first == (official ? "codex-official-launch" : "codex-launch"),
              permissions == mode.label(for: .codex), official || (history.configured_model ?? history.model) == model
        else { throw BackendError(message: "会话、权限或调用配置已变化，已保留图形对话。") }
        var options = ["-I", script, official ? "codex-official-launch" : "history-resume-original",
                       "--workspace", workspace, "--client", "codex", "--permission-mode", mode.rawValue,
                       "--history-ref", history.history_ref, "--session-id", history.sessionID, "--finished-turn", turn]
        if let index = args.firstIndex(of: "--reasoning-effort"), index + 1 < args.endIndex {
            options += ["--reasoning-effort", args[index + 1]]
        }
        let spec = TerminalLaunchSpec(executable: launchSpec.executable, arguments: options,
                                      workspace: workspace, environment: launchSpec.environment)
        let profile = KeyProfile(id: profileID, name: profileName, gateway: gateway)
        return TerminalSession(client: .codex, profile: profile, model: model, workspace: workspace,
                               sessionMode: .resume, gateway: gateway, launchSpec: spec,
                               sourceHistoryRef: history.history_ref,
                               customTitle: customTitle ?? (history.custom_title == true ? history.title : nil),
                               autoTitle: history.title,
                               permissions: permissions, effortOptions: effortOptions)
    }
}

struct BackendClient: Sendable {
    let scriptURL: URL
    let pythonPath: String

    init(scriptURL: URL, pythonPath: String) {
        self.scriptURL = scriptURL
        self.pythonPath = pythonPath
    }

    init() throws {
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("backend/workbench_backend.py")
        let development = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Projects/agent-workbench/backend/workbench_backend.py")
        if let bundled, FileManager.default.isReadableFile(atPath: bundled.path) {
            scriptURL = bundled
        } else if FileManager.default.isReadableFile(atPath: development.path) {
            scriptURL = development
        } else {
            throw BackendError(message: "找不到本机 Claude 后端脚本。请重新构建应用。")
        }
        let environment = ProcessInfo.processInfo.environment
        let configuredPython = (environment["WORKBENCH_PYTHON"] ?? environment["CCHP_MANAGER_PYTHON"]).map { [$0] } ?? []
        let pathCandidates = (environment["PATH"] ?? "")
            .split(separator: ":")
            .map { String($0) + "/python3" }
        // Finder's PATH often selects the system Python with an older TLS stack first.
        let runtime = Bundle.main.resourceURL?.appendingPathComponent("Python/run-python").path
        let candidates = configuredPython + (runtime.map { [$0] } ?? [])
            + ["/opt/homebrew/bin/python3", "/usr/local/bin/python3",
               NSHomeDirectory() + "/miniconda3/bin/python3"]
            + pathCandidates
            + ["/usr/bin/python3"]
        guard let python = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw BackendError(message: "找不到 Python 3；无法启动隔离后端。")
        }
        pythonPath = python
    }

    func desktopClients(install: String? = nil, progress: ClientProgressHandler? = nil) async throws -> [DesktopClient] {
        var args = install.map { ["clients-install", "--client", $0] } ?? ["clients-list"]
        if progress != nil { args.append("--client-progress") }
        return try JSONDecoder().decode([DesktopClient].self, from: await run(args, clientProgress: progress))
    }

    func run(_ arguments: [String], stdin: Data? = nil, clientProgress: ClientProgressHandler? = nil) async throws -> Data {
        let script = scriptURL.path
        let python = pythonPath
        return try await Task.detached(priority: .userInitiated) {
            let process = Process()
            let output = Pipe()
            let errors = Pipe()
            process.executableURL = URL(fileURLWithPath: python)
            process.arguments = [script] + arguments
            process.standardOutput = output
            process.standardError = errors
            if stdin != nil {
                process.standardInput = Pipe()
            }
            do {
                try process.run()
                if let stdin, let input = process.standardInput as? Pipe {
                    input.fileHandleForWriting.write(stdin)
                    try input.fileHandleForWriting.close()
                }
                let data: Data
                if let clientProgress {
                    data = await ClientInstallProgress.read(output.fileHandleForReading, report: clientProgress)
                } else {
                    data = output.fileHandleForReading.readDataToEndOfFile()
                }
                let errorData = errors.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else {
                    let message = String(data: errorData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    throw BackendError(message: message?.isEmpty == false ? message! : "本机后端退出，代码 \(process.terminationStatus)。")
                }
                return data
            } catch let error as BackendError {
                throw error
            } catch {
                throw BackendError(message: "无法运行本机后端：\(error.localizedDescription)")
            }
        }.value
    }
}

@MainActor
final class ManagerModel: ObservableObject {
    private static let screenCapturePromptedKey = "systemPermission.screenCapturePrompted.v1"

    @Published var isToolsPresented = false

    // TCC permissions are granted by macOS, so the workbench can only check
    // them and bring the user to the system prompt/settings before a session.
    @Published private(set) var screenCaptureAuthorized = CGPreflightScreenCaptureAccess()
    @Published private(set) var screenCaptureAvailable: Bool?
    @Published private(set) var screenCaptureProbeMessage = "尚未检查实际截图能力"
    @Published private(set) var accessibilityAuthorized = AXIsProcessTrusted()
    @Published private(set) var screenCaptureRequired = false
    @Published private(set) var screenCaptureRequiredClients = Set<String>()
    @Published private(set) var permissionsPreflightComplete = false

    func manageTools(_ action: String, client: ClientKind, payload: [String: Any]? = nil) async throws -> ToolBridgeState {
        guard let backend else { throw BackendError(message: "后端尚未就绪") }
        let input = try payload.map { try JSONSerialization.data(withJSONObject: $0) }
        let result = try await backend.run([action, "--client", client.rawValue], stdin: input)
        return try JSONDecoder().decode(ToolBridgeState.self, from: result)
    }

    func refreshSystemPermissionStatus() {
        screenCaptureAuthorized = CGPreflightScreenCaptureAccess()
        accessibilityAuthorized = AXIsProcessTrusted()
        if !screenCaptureAuthorized {
            screenCaptureAvailable = false
            screenCaptureProbeMessage = "macOS 尚未授予屏幕录制权限"
        }
    }

    func refreshScreenCaptureAvailability() async {
        refreshSystemPermissionStatus()
        guard screenCaptureAuthorized, let backend else {
            screenCaptureAvailable = false
            return
        }
        do {
            let data = try await backend.run(["screen-probe"])
            let probe = try JSONDecoder().decode(ScreenCaptureProbe.self, from: data)
            screenCaptureAvailable = probe.available
            screenCaptureProbeMessage = probe.message
        } catch {
            screenCaptureAvailable = false
            screenCaptureProbeMessage = "实际截图探测失败：\(error.localizedDescription)"
        }
    }

    @discardableResult
    func requestScreenCapturePermission() -> Bool {
        refreshSystemPermissionStatus()
        if !screenCaptureAuthorized {
            // macOS remembers this decision per app identity. Calling the
            // request API on every launch makes a stale TCC entry look like a
            // repeated workbench prompt, especially after an ad-hoc update.
            UserDefaults.standard.set(true, forKey: Self.screenCapturePromptedKey)
            _ = CGRequestScreenCaptureAccess()
            refreshSystemPermissionStatus()
        }
        return screenCaptureAuthorized
    }

    @discardableResult
    func openScreenCaptureSettings() -> Bool {
        openPrivacySettings(.screenCapture)
    }

    @discardableResult
    func openAccessibilitySettings() -> Bool {
        openPrivacySettings(.accessibility)
    }

    @discardableResult
    private func openPrivacySettings(_ pane: SystemPrivacyPane) -> Bool {
        for url in pane.settingsURLs where NSWorkspace.shared.open(url) {
            return true
        }
        return false
    }

    /// Reads the enabled tool configuration and resolves TCC state before a
    /// model session is launched. The active client is checked first, then
    /// the remaining clients so switching clients does not defer the first prompt.
    func prepareSystemPermissions() async {
        refreshSystemPermissionStatus()
        guard backend != nil else { return }
        var requiredClients = Set<String>()
        for client in [activeClient] + ClientKind.allCases.filter({ $0 != activeClient }) {
            if let state = try? await manageTools("tools-get", client: client) {
                if state.screen { requiredClients.insert(client.rawValue) }
            }
        }
        screenCaptureRequiredClients = requiredClients
        screenCaptureRequired = !requiredClients.isEmpty
        if screenCaptureRequired && !screenCaptureAuthorized {
            // Preflight every launch, but only open the macOS consent prompt
            // once. Later launches show the settings action instead of
            // asking again when the app identity or TCC state changed.
            let prompted = UserDefaults.standard.bool(forKey: Self.screenCapturePromptedKey)
            if !prompted {
                _ = requestScreenCapturePermission()
            }
        }
        if screenCaptureRequired && screenCaptureAuthorized {
            await refreshScreenCaptureAvailability()
        }
        permissionsPreflightComplete = true
        if screenCaptureRequired && !screenCaptureAuthorized {
            statusMessage = "已启用屏幕读取，但 macOS 尚未授权屏幕录制；请先完成系统授权，再启动 Agent。"
            isStatusError = true
            if !isAgentPermissionsPresented { isToolsPresented = true }
        }
    }

    /// Called when the user enables screen reading in the tool sheet. This
    /// keeps the system prompt adjacent to the setting change.
    func prepareScreenCapture(client: ClientKind) async {
        refreshSystemPermissionStatus()
        guard let state = try? await manageTools("tools-get", client: client), state.screen else {
            updateScreenRequirement(client: client, enabled: false)
            return
        }
        updateScreenRequirement(client: client, enabled: true)
        if !screenCaptureAuthorized { _ = requestScreenCapturePermission() }
        await refreshScreenCaptureAvailability()
    }

    private func updateScreenRequirement(client: ClientKind, enabled: Bool) {
        if enabled { screenCaptureRequiredClients.insert(client.rawValue) }
        else { screenCaptureRequiredClients.remove(client.rawValue) }
        screenCaptureRequired = !screenCaptureRequiredClients.isEmpty
    }

    /// Called while the tool sheet is being edited. The saved requirement is
    /// updated only after tools-save succeeds, so cancelling the sheet cannot
    /// leave a stale launch block behind.
    func screenCaptureSettingChanged(_ enabled: Bool, client: ClientKind) {
        if enabled && !screenCaptureAuthorized {
            _ = requestScreenCapturePermission()
        }
    }

    func applyScreenCaptureSetting(_ enabled: Bool, client: ClientKind) {
        updateScreenRequirement(client: client, enabled: enabled)
        screenCaptureSettingChanged(enabled, client: client)
    }

    func canLaunchWithConfiguredScreenTool(for client: ClientKind) -> Bool {
        !screenCaptureRequiredClients.contains(client.rawValue) || (screenCaptureAuthorized && screenCaptureAvailable != false)
    }

    @Published private(set) var agentPermissions = AgentPermissions.load()
    @Published var isAgentPermissionsPresented = AgentPermissions.load() == nil

    func saveAgentPermissions(_ settings: AgentPermissions) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: AgentPermissions.storageKey)
        agentPermissions = settings
        isAgentPermissionsPresented = false
        statusMessage = "已保存权限设置；之后新建、恢复和分支的工作台会话使用此设置。"
        isStatusError = false
        Task { await prepareSystemPermissions() }
    }

    private func ensureAgentPermissions() -> Bool {
        guard agentPermissions != nil else {
            isAgentPermissionsPresented = true
            return false
        }
        return true
    }
    @Published var activeClient: ClientKind = .claude {
        didSet {
            if activeClient != .codex && launchScope == .official { launchScope = .workbench }
            if let history = selectedHistory, history.clientKind != activeClient {
                selectedHistory = nil
                sessionMode = .new
            }
            UserDefaults.standard.set(activeClient.rawValue, forKey: "client.kind")
            statusMessage = activeClient == .agy ? "Antigravity 可使用工作台调用配置或系统 CLI。" : activeClient == .codex
                ? "Codex 使用独立 CODEX_HOME，不会修改原配置。"
                : "Claude 使用隔离设置、MCP 和会话目录。"
            isStatusError = false
        }
    }
    @Published private var agyProtocols = UserDefaults.standard.dictionary(forKey: "agy.protocols") as? [String: String] ?? [:]
    func agyProtocol(for profileID: String) -> String? { agyProtocols[profileID] }
    var agyProtocol: String {
        get { agyProtocols[selectedProfileID] ?? "openai" }
        set {
            agyProtocols[selectedProfileID] = newValue
            UserDefaults.standard.set(agyProtocols, forKey: "agy.protocols")
        }
    }
    var usesSystemCLI: Bool { launchScope == .system }
    var usesOfficialCodex: Bool { launchScope == .official && activeClient == .codex }
    var availableScopes: [LaunchScope] { LaunchScope.allCases.filter { $0 != .official || activeClient == .codex } }
    @Published var launchScope: LaunchScope = .workbench {
        didSet {
            reasoningDefaults.set(launchScope.rawValue, forKey: LaunchScope.sharedKey)
            if launchScope != .workbench { selectedHistory = nil; sessionMode = .new }
        }
    }
    @Published private(set) var officialStatus: OfficialCodex.Status = .unknown
    @Published private(set) var officialAction: OfficialCodex.Action?
    @Published private(set) var officialNotice = ""
    private var officialProcess: Process?
    var officialRunning: Bool { terminalSessions.contains { $0.isRunning && $0.profileID == OfficialCodex.profile.id } }
    @Published var profiles: [KeyProfile] = []
    @Published var routes: [RouteConfig] = []
    @Published var isRouteComposerPresented = false
    @Published var editingRouteID: String? = nil
    @Published var isVaultSyncPresented = false
    @Published private(set) var vaultSyncStatus = VaultSyncStatusSnapshot()
    private let vaultSyncStore = VaultSyncStore()
    @Published var routeRuntimeStatus = RouteRuntimeStatus()
    private let routeProxy = RouteProxyController()
    private var routeStatusTask: Task<Void, Never>?
    @Published var selectedProfileID = ""
    @Published var models: [String] = []
    @Published var selectedModel = "" {
        didSet {
            if !selectedModel.isEmpty {
                modelCatalog.remember(profile: selectedProfileID, gateway: gateway, catalogURL: selectedProfile?.model_catalog_url ?? "", selected: selectedModel)
            }
        }
    }
    @Published private(set) var modelLoadError = ""
    @Published private(set) var isUsingCachedModels = false
    @Published var modelSearch = ""
    @Published var modelFilter: ModelFilter = .all
    @Published var workspace = ""
    @Published var workspaces: [String] = []
    @Published var sessionMode: SessionMode = .new
    @Published var gateway = "http://127.0.0.1:8081"
    @Published var defaultGateway = "http://127.0.0.1:8081"
    @Published var isLoading = true
    @Published var isLoadingModels = false
    @Published var isModelPickerPresented = false
    @Published var isGatewaySettingsPresented = false
    @Published private(set) var editingProfile: KeyProfile?
    @Published var profileNameDraft = ""
    @Published var isTerminalAppearancePresented = false
    @Published var gatewayDraft = "http://127.0.0.1:8081"
    @Published var modelCatalogURLDraft = ""
    @Published var sharedModelCatalogDraft = true
    @Published var readModelsOnSave = true
    @Published var gatewaySettingsError = ""
    @Published var isSavingGateway = false
    @Published var isAddProfilePresented = false
    @Published var isAddingProfile = false
    @Published var isDeletingProfile = false
    @Published var isRestoreConfirmationPresented = false
    @Published private(set) var isFindingRecentSession = false
    @Published var isHistoryPresented = false {
        didSet { if !isHistoryPresented { pickingTab = nil } }
    }
    @Published var isLoadingHistory = false
    @Published var historySessions: [LocalHistoryEntry] = []
    @Published var historyProjects: [HistoryProject] = []
    @Published var selectedHistory: LocalHistoryEntry?
    @Published var archivingHistoryRef = ""
    @Published private var reasoningPreferences: [String: String] = [:]
    private var reasoningDefaults = UserDefaults.standard
    private func effortOptions(_ client: ClientKind, _ profile: KeyProfile?, _ gateway: String, _ model: String) -> EffortOptions {
        let declared = modelCatalog.entry(profile: profile?.id ?? "", gateway: gateway, catalogURL: profile?.model_catalog_url ?? "").effortLevels?[model]
        return EffortOptions(client: client, gateway: gateway, model: model, declared: declared)
    }
    var selectedEffortOptions: EffortOptions { effortOptions(activeClient, selectedProfile, gateway, selectedModel) }
    var selectedReasoningEffort: String {
        get { reasoningEffort(client: activeClient, profile: selectedProfileID, model: selectedModel, gateway: gateway, protocolName: agyProtocol) }
        set {
            guard selectedEffortOptions.levels.contains(newValue) else { return }
            reasoningPreferences[ReasoningEffort.key(client: activeClient, profile: selectedProfileID, model: selectedModel, gateway: gateway, agyProtocol: agyProtocol)] = newValue
            reasoningDefaults.set(reasoningPreferences, forKey: "reasoning.preferences")
        }
    }
    private func reasoningEffort(client: ClientKind, profile: String, model: String, gateway: String, protocolName: String = "openai") -> String {
        let value = reasoningPreferences[ReasoningEffort.key(client: client, profile: profile, model: model, gateway: gateway, agyProtocol: protocolName)] ?? "default"
        return ReasoningEffort.levels.contains(value) ? value : "default"
    }
    func insertReasoningCommand(sessionID: UUID, level: String) {
        guard selectedTerminalID == sessionID, let session = selectedTerminal, session.isRunning,
              session.effortOptions.levels.contains(level), let command = ReasoningEffort.command(client: session.client, level: level),
              session.control.insertNativeCommand(command) else { setError("请选择仍在运行的目标终端。"); return }
        statusMessage = "已填入 \(command)；请确认输入框内容后按回车，生效情况由 CLI 确认。"
        isStatusError = false
    }
    @Published var historyError = ""
    @Published var historyWarning = ""
    @Published var historyScope: String = "workspace"
    @Published var addProfileError = ""
    @Published var addProfileStatus = ""
    @Published var statusMessage = "正在读取本机配置…"
    @Published var isStatusError = false
    @Published var terminalSessions: [TerminalSession] = []
    @Published private(set) var tabLayout = WorkspaceTabs()
    @Published private(set) var restoringTabID: UUID?
    @Published private(set) var navigatorRows: [LocalHistoryEntry] = []
    @Published private(set) var navigatorNotice = ""
    private var navigatorRequest: UUID?
    private var scheduledRefresh: Task<Void, Never>?
    private var layoutURL: URL?
    private var pickingTab: WorkspaceTab?
    private var lastReferenceScan = Date.distantPast
    @Published private(set) var selectedTerminalID: UUID?
    @Published private(set) var conversationTabs: Set<UUID> = []
    @Published private(set) var interactiveTabs: Set<UUID> = []
    @Published private(set) var checkingTerminal: Set<UUID> = []
    private var terminalHandoffs: [UUID: TerminalSession] = [:]
    @Published private(set) var activities: [UUID: SessionActivity] = [:]
    @Published var forkTargetEntry: LocalHistoryEntry?
    @Published var isResolvingFork = false
    private let notifier = SessionNotifier()
    private let transcriptMonitor = TranscriptMonitor()
    private var refreshingActivities = false
    @Published var usage = UsageSnapshot.empty
    @Published var isLoadingUsage = false
    @Published var usageError = ""
    @Published var modelPricing: ModelPricingSnapshot?
    @Published var isLoadingPricing = false
    @Published var pricingError = ""
    @Published private var favoriteKeys = Set(UserDefaults.standard.stringArray(forKey: "models.favorite") ?? [])
    let terminalStyle: SharedTerminalStyle
    @Published private(set) var remoteEnabled = false
    let remoteControl = RemoteControl()
    let sshBridge = SSHBridge()
    @Published var sshSetupPresented = false
    @Published var sshAlias = ""
    @Published var sshProject = "~"
    @Published var sshClient: ClientKind = .codex
    private var sshBookmarkID: UUID?
    private var remoteServer: RemoteHTTPServer?
    private let remoteDiscovery = RemoteDiscoveryPublisher()
    @Published private(set) var remoteDiscoveryMessage = ""
    private let remoteAttachments = RemoteAttachments()

    func setRemoteEnabled(_ enabled: Bool) {
        if !enabled {
            sshBridge.stop()
            for session in terminalSessions { session.control.replay.release() }
            remoteDiscovery.stop(); remoteDiscoveryMessage = ""
            remoteServer?.stop(); remoteServer = nil; remoteEnabled = false
            UserDefaults.standard.set(false, forKey: "remote.enabled")
            return
        }
        guard remoteServer == nil else { return }
        do {
            remoteServer = try RemoteHTTPServer(endpoint: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".agent-workbench/remote.json")) { [weak self] data in
                guard let self else { return Data("{\"ok\":false,\"error\":\"电脑工作台已退出\"}".utf8) }
                return await self.handleRemoteRequest(data)
            }
            remoteEnabled = true
            refreshRemoteDiscovery()
            UserDefaults.standard.set(true, forKey: "remote.enabled")
        } catch { setError("无法启动手机接续服务：\(error.localizedDescription)") }
    }

    func restoreRemoteService() {
        if UserDefaults.standard.bool(forKey: "remote.enabled") { setRemoteEnabled(true) }
    }

    func refreshRemoteDiscovery(port: Int? = nil) {
        if let port { UserDefaults.standard.set(port, forKey: "remote.ssh.port") }
        guard remoteEnabled else { return }
        let savedPort = UserDefaults.standard.integer(forKey: "remote.ssh.port")
        let key = (try? String(contentsOfFile: "/etc/ssh/ssh_host_ed25519_key.pub", encoding: .utf8)) ?? ""
        remoteDiscovery.onFailure = { [weak self] message in
            Task { @MainActor [weak self] in self?.remoteDiscoveryMessage = message }
        }
        do {
            try remoteDiscovery.start(publicKey: key, port: savedPort == 0 ? 22 : savedPort)
            remoteDiscoveryMessage = "局域网自动发现已开启；换网后手机会核对电脑身份并更新地址"
        } catch { remoteDiscoveryMessage = error.localizedDescription }
    }

    private func remoteSessionRow(_ session: TerminalSession) -> [String: Any] {
        let item = activity(session)
        var row: [String: Any] = ["id": session.id.uuidString, "title": session.title, "client": session.client.rawValue,
         "workspace": session.workspace, "profile_id": session.profileID, "model": session.model,
         "scope": session.isGlobal ? "system" : session.profileID == OfficialCodex.profile.id ? "official" : "workbench", "permissions": session.permissions,
         "running": session.isRunning, "remote_control": session.control.replay.hasRemoteControl,
         "phase": session.isRunning ? item.phase.rawValue : "unknown",
         "last_activity": (item.lastActivity ?? session.openedAt).timeIntervalSince1970]
        if let chat = session.chat {
            row["chat"] = true
            row["phase"] = chat.snapshot.activityPhase.rawValue
            row["last_activity"] = chat.lastUpdate.timeIntervalSince1970
        }
        if session.isRunning, let reply = RemoteConversation.replyID(item.transcript, openedAt: session.openedAt) {
            row["reply_id"] = reply
        }
        return row
    }

    func handleRemoteRequest(_ data: Data, relay: Bool = false) async -> Data {
        let response: [String: Any]
        do {
            guard (relay ? remoteControl.running : remoteEnabled), let request = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let op = request["op"] as? String else { throw RemoteWorkbenchError.invalid("请求无效") }
            if op != "ping" {
                guard let clientID = request["client_id"] as? String, UUID(uuidString: clientID) != nil else { throw RemoteWorkbenchError.invalid("控制端标识无效") }
            }
            var value = try await remoteOperation(request, op: op, relay: relay)
            if !relay, op == "state", let phone = remoteControl.status?.phone, var state = value as? [String: Any] {
                state["phone_auth"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(phone))
                value = state
            }
            response = ["ok": true, "value": value]
        } catch { response = ["ok": false, "error": error.localizedDescription] }
        return (try? JSONSerialization.data(withJSONObject: response)) ?? Data("{\"ok\":false,\"error\":\"响应无法编码\"}".utf8)
    }

    private func remoteOperation(_ request: [String: Any], op: String, relay: Bool) async throws -> Any {
        func text(_ key: String) -> String { request[key] as? String ?? "" }
        if op == "ping" { return ["schema": 1] }
        if op == "phone-auth", !relay {
            try remoteControl.forwardPhoneRequest(request)
            return ["submitted": true]
        }
        guard let backend else { throw RemoteWorkbenchError.invalid("电脑工作台正在读取配置") }
        if op == "state" {
            return ["schema": 1, "platform": "macos", "clients": ClientKind.allCases.map(\.rawValue), "capabilities": ["sessions", "observe", "conversation", "conversation-send", "conversation-file-v1", "chat-v1", "chat-attachments-v1", "launch", "system-cli", "official-codex", "history", "history-archive", "history-projects", "history-project-archive", "reasoning-effort", "models", "attachments"],
                    "profiles": profiles.map { ["id": $0.id, "name": $0.name, "gateway": $0.gateway ?? defaultGateway, "model_catalog_url": $0.model_catalog_url ?? ""] },
                    "workspace": workspace, "workspaces": workspaces, "client": activeClient.rawValue, "agy_protocols": agyProtocols.filter { profiles.map(\.id).contains($0.key) },
                    "profile_id": selectedProfileID, "model": selectedModel,
                    "permissions": Dictionary(uniqueKeysWithValues: ClientKind.allCases.map { ($0.rawValue, agentPermissions?.mode(for: $0).rawValue ?? "unreviewed") }),
                    "sessions": terminalSessions.filter { $0.sshHost == nil }.map(remoteSessionRow)] as [String: Any]
        }
        if op == "models" {
            guard profiles.contains(where: { $0.id == text("profile_id") }) else { throw RemoteWorkbenchError.invalid("电脑调用配置不存在") }
            let data = try await backend.run(["profile-models", "--profile-id", text("profile_id")])
            return try JSONSerialization.jsonObject(with: data)
        }
        if op == "history" {
            var args = ["history-list-global"]
            if request["include_archived"] as? Bool == true { args += ["--include-archived"] }
            if !text("workspace").isEmpty { args += ["--workspace", text("workspace")] }
            let client = ClientKind(rawValue: text("client"))
            if let client { args += ["--client", client.rawValue] }
            if client == nil || client == .agy {
                return try JSONSerialization.jsonObject(with: await backend.run(args + ["--include-agy"], stdin: agyHistoryCatalog()))
            }
            return try JSONSerialization.jsonObject(with: await backend.run(args))
        }
        if op == "history-archive" {
            guard let archived = request["archived"] as? Bool else { throw RemoteWorkbenchError.invalid("归档状态无效") }
            try await updateHistoryArchive(reference: text("history_ref"), sessionID: text("history_id"), client: text("client"), archived: archived)
            return ["archived": archived]
        }
        if op == "history-projects" {
            let args = request["include_archived"] as? Bool == true ? ["history-projects", "--include-archived"] : ["history-projects"]
            return try JSONSerialization.jsonObject(with: await backend.run(args))
        }
        let historyMetadataOperations: [String: (String, [String: Any])] = [
            "history-rename": ("history-rename-stdin", ["history_ref": text("history_ref"), "title": text("title")]),
            "history-project-create": ("history-project-create-stdin", ["name": text("name"), "parent_id": request["parent_id"] ?? NSNull()]),
            "history-project-rename": ("history-project-rename-stdin", ["project_id": text("project_id"), "name": text("name")]),
            "history-project-archive": ("history-project-archive-stdin", ["project_id": text("project_id"), "archived": request["archived"] ?? NSNull()]),
            "history-project-delete": ("history-project-delete-stdin", ["project_id": text("project_id")]),
            "history-project-assign": ("history-project-assign-stdin", ["history_ref": text("history_ref"), "project_id": request["project_id"] ?? NSNull()])
        ]
        if let (action, payload) = historyMetadataOperations[op] {
            let data = try JSONSerialization.data(withJSONObject: payload)
            return try JSONSerialization.jsonObject(with: await backend.run([action], stdin: data))
        }
        if op == "launch" {
            let requestedEffort = request["reasoning_effort"] as? String
            if request["reasoning_effort"] != nil && (requestedEffort == nil || !ReasoningEffort.levels.contains(requestedEffort!)) {
                throw RemoteWorkbenchError.invalid("思考强度无效")
            }
            guard !installingApplicationUpdate, let client = ClientKind(rawValue: text("client")) else { throw RemoteWorkbenchError.invalid("电脑正在更新或客户端无效") }
            if text("scope") != "system" {
                if !permissionsPreflightComplete { await prepareSystemPermissions() }
                guard canLaunchWithConfiguredScreenTool(for: client) else {
                    throw RemoteWorkbenchError.invalid("电脑屏幕读取工具尚未获得 macOS 屏幕录制授权，请先在电脑工作台完成系统授权")
                }
            }
            let directory = text("workspace")
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else { throw RemoteWorkbenchError.invalid("电脑项目目录不存在") }
            let action = text("history_action")
            let official = text("scope") == "official"
            if let flag = request["chat"], CFGetTypeID(flag as CFTypeRef) != CFBooleanGetTypeID() {
                throw RemoteWorkbenchError.invalid("图形对话启动参数无效。")
            }
            let chat = request["chat"] as? Bool == true
            if chat && (client != .codex || !(official || text("scope") == "workbench") ||
                        !(text("mode").isEmpty || text("mode") == "new") ||
                        !action.isEmpty || !text("history_ref").isEmpty || !text("history_id").isEmpty) {
                throw RemoteWorkbenchError.invalid("图形对话仅支持使用工作台配置或官方账号新建 Codex 会话。")
            }
            if official {
                guard client == .codex, (action.isEmpty || action == "recent"), text("profile_id").isEmpty,
                      text("model").isEmpty, text("history_ref").isEmpty, requestedEffort == nil else {
                    throw RemoteWorkbenchError.invalid("官方账号仅支持新建或恢复原 Codex 对话。")
                }
                await manageOfficialCodex(.status)
                guard officialStatus == .signedIn, officialAction == nil, relay || remoteEnabled else {
                    throw RemoteWorkbenchError.invalid("请先在电脑工作台的「官方账号」完成 ChatGPT 登录")
                }
            }
            var previous = Set(terminalSessions.map(\.id))
            var originalReference: String?
            if official && action.isEmpty {
                launchOfficialCodex(directory: directory, chat: chat)
            } else if !action.isEmpty {
                var historyArgs = ["history-list-global", "--workspace", directory]
                if action != "recent" { historyArgs += ["--include-archived"] }
                let rows = try await readDesktopHistory(historyArgs, client: client)
                previous = Set(terminalSessions.map(\.id))
                let entry = action == "recent" ? OfficialCodex.recent(in: rows, officialOnly: official)
                    : rows.first(where: { $0.history_ref == text("history_ref") })
                guard let entry else {
                    throw RemoteWorkbenchError.invalid(official ? "电脑当前项目暂无 Codex 官方账号对话可恢复。" : "电脑当前项目找不到这条对话")
                }
                if action == "original" || action == "recent" {
                    let running = terminalSessions.filter { $0.isRunning && $0.workspace == directory && $0.client == client }
                    if let existing = running.first(where: { $0.owns(entry) }) { return remoteSessionRow(existing) }
                    if running.contains(where: { $0.sourceHistoryRef == nil && $0.chat == nil }) {
                        throw RemoteWorkbenchError.invalid("此项目有正在运行的会话，请从电脑运行列表接续；要恢复其他历史，请先确认原会话已结束")
                    }
                    originalReference = entry.history_ref
                    restoreOriginal(entry, reasoningEffort: requestedEffort)
                }
                else if action == "fork" {
                    guard ensureAgentPermissions(), let profile = profiles.first(where: { $0.id == text("profile_id") }), !text("model").isEmpty else { throw RemoteWorkbenchError.invalid("请先在电脑确认权限并选择调用配置、模型") }
                    launchWorkbench(client: client, profile: profile, model: text("model"), directory: directory, targetGateway: profile.gateway ?? defaultGateway, mode: .resume, history: entry, effort: requestedEffort)
                } else { throw RemoteWorkbenchError.invalid("历史操作无效") }
            } else if text("scope") == "system" { launchGlobal(client: client, directory: directory) }
            else {
                guard ensureAgentPermissions(), let profile = profiles.first(where: { $0.id == text("profile_id") }), !text("model").isEmpty else { throw RemoteWorkbenchError.invalid("请先在电脑确认权限并选择调用配置、模型") }
                launchWorkbench(client: client, profile: profile, model: text("model"), directory: directory, targetGateway: profile.gateway ?? defaultGateway, mode: .new, history: nil, effort: requestedEffort, chat: chat)
            }
            guard let session = terminalSessions.first(where: {
                !previous.contains($0.id) && $0.client == client && $0.workspace == directory &&
                    (originalReference == nil || $0.sourceHistoryRef == originalReference)
            }) else { throw RemoteWorkbenchError.invalid(isStatusError ? statusMessage : "电脑未能启动所选会话，请检查电脑工作台提示") }
            return remoteSessionRow(session)
        }
        guard let id = UUID(uuidString: text("session_id")), let session = terminalSessions.first(where: { $0.id == id && $0.sshHost == nil }) else { throw RemoteWorkbenchError.invalid("电脑会话已结束或不存在，请刷新") }
        let clientID = text("client_id")
        if op == "conversation-file" {
            guard session.isRunning, session.client == .codex,
                  session.chat != nil || activity(session).transcript != nil else {
                throw RemoteWorkbenchError.invalid("当前对话不可用，请刷新后重试。")
            }
            let workspace = session.workspace, path = text("path")
            let document = try await Task.detached(priority: .userInitiated) {
                try ConversationFile.remotePreview(workspace: workspace, path: path)
            }.value
            guard (relay || remoteEnabled), session.isRunning, terminalSessions.contains(where: { $0 === session })
            else { throw RemoteWorkbenchError.invalid("电脑会话已断开。") }
            return document
        }
        if op == "attachment" || op == "attachment-cancel" {
            if op == "attachment-cancel" {
                remoteAttachments.cancel(id: text("upload_id"), session: id.uuidString, owner: clientID)
                return ["ok": true]
            }
            guard session.isRunning else { throw RemoteWorkbenchError.invalid("会话已结束。") }
            _ = try session.control.replay.requireControl(clientID)
            return try remoteAttachments.receive(request, session: id.uuidString, owner: clientID)
        }
        if let chat = session.chat {
            guard op == "chat" else { throw RemoteWorkbenchError.invalid("请使用图形对话接续此会话。") }
            return try await chat.remote(request, sessionID: id.uuidString, client: clientID, uploads: remoteAttachments)
        }
        switch op {
        case "conversation", "conversation-send":
            return try await RemoteConversation.handle(request, sending: op == "conversation-send",
                                                        session: session, activity: activity(session), uploads: remoteAttachments) { submission in
                let data = try await backend.run(["codex-queue-stdin"], stdin: JSONEncoder().encode(submission))
                return try JSONDecoder().decode(TerminalConversation.Receipt.self, from: data)
            }
        case "attachment-paste":
            let path = try remoteAttachments.path(id: text("upload_id"), session: id.uuidString, owner: clientID)
            let input = "\u{1b}[200~" + shellQuote(path) + " " + "\u{1b}[201~"
            try session.control.remoteInput(Data(input.utf8), client: clientID, inputID: text("upload_id"))
            return ["attached": true]
        case "observe", "attach":
            guard session.isRunning else { throw RemoteWorkbenchError.invalid("电脑进程已退出；请使用恢复历史") }
            if op == "attach" { session.control.replay.claim(clientID) }
            return remoteSessionRow(session)
        case "output":
            var value = session.control.replay.snapshot(after: request["after"] as? Int ?? 0, client: clientID,
                                                        readOnly: request["read_only"] as? Bool == true)
            value["exit_code"] = session.isRunning ? NSNull() : (session.exitCode ?? 0) as Any
            return value
        case "input":
            guard session.isRunning, let bytes = Data(base64Encoded: text("data")), bytes.count <= 65_536 else { throw RemoteWorkbenchError.invalid("终端已退出或输入过大") }
            try session.control.remoteInput(bytes, client: clientID, inputID: text("input_id")); return ["accepted": true]
        case "resize":
            try session.control.remoteResize(cols: request["cols"] as? Int ?? 80, rows: request["rows"] as? Int ?? 24, client: clientID); return ["ok": true]
        case "detach": session.control.replay.release(clientID); return ["detached": true]
        case "stop":
            _ = try session.control.replay.requireControl(clientID)
            session.stop(); return ["stopping": true]
        default: throw RemoteWorkbenchError.invalid("电脑版本尚不支持此功能")
        }
    }

    private var backend: BackendClient?
    private let modelCatalog: ModelCatalogCache
    private let modelLoader: (@Sendable (String) async throws -> ModelResponse)?
    private var modelRequestID: UUID?
    private var pendingSessionMode: SessionMode = .new
    private var lastPricingRefresh: Date?
    private var pricingRequest: UUID?

    init(modelDefaults: UserDefaults = .standard,
         modelLoader: (@Sendable (String) async throws -> ModelResponse)? = nil,
         backend: BackendClient? = nil,
         terminalStyle: SharedTerminalStyle? = nil) {
        self.backend = backend
        self.terminalStyle = terminalStyle ?? SharedTerminalStyle()
        modelCatalog = ModelCatalogCache(defaults: modelDefaults)
        reasoningDefaults = modelDefaults
        reasoningPreferences = modelDefaults.dictionary(forKey: "reasoning.preferences") as? [String: String] ?? [:]
        self.modelLoader = modelLoader
        activeClient = ClientKind(rawValue: UserDefaults.standard.string(forKey: "client.kind") ?? "") ?? .claude
        launchScope = LaunchScope.restore(from: modelDefaults, client: activeClient)
        notifier.configure { [weak self] id in self?.selectTab(id) }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.routeProxy.stop() }
        }
    }

    var selectedProfile: KeyProfile? {
        profiles.first { $0.id == selectedProfileID }
            ?? routes.first { $0.id == selectedProfileID }?.asVirtualProfile
    }

    func profileOrRoute(id: String) -> KeyProfile? {
        profiles.first { $0.id == id }
            ?? routes.first { $0.id == id }?.asVirtualProfile
    }

    func cachedModels(for profile: KeyProfile) -> [String] {
        modelCatalog.entry(profile: profile.id, gateway: profile.gateway ?? defaultGateway, catalogURL: profile.model_catalog_url ?? "").models
    }

    func profileName(for tab: WorkspaceTab) -> String {
        if let host = tab.sshHost { return "SSH · \(host)" }
        if tab.isGlobal { return "系统 CLI" }
        if tab.profileID == OfficialCodex.profile.id { return OfficialCodex.profile.name }
        return profileOrRoute(id: tab.profileID)?.name ?? "原配置不可用"
    }

    func openRouteComposer(editing routeID: String? = nil) {
        editingRouteID = routeID
        isRouteComposerPresented = true
    }

    func ensureRouteProxyRunning() async throws {
        guard let backend else { throw BackendError(message: "本机后端尚未就绪。") }
        try await routeProxy.ensureStarted(backend: backend)
        startRouteStatusPollingIfNeeded()
    }

    private func startRouteStatusPollingIfNeeded() {
        guard routeStatusTask == nil else { return }
        routeStatusTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, self.routeProxy.isRunning else { continue }
                if self.terminalSessions.contains(where: { $0.isRunning && $0.profileID.hasPrefix("route-") }) {
                    await self.refreshRouteRuntimeStatus()
                }
            }
        }
    }

    func refreshRouteRuntimeStatus(routeID: String? = nil) async {
        if let status = await routeProxy.fetchStatus(routeID: routeID) {
            routeRuntimeStatus = status
        }
    }

    func saveRoute(_ route: RouteConfig) async throws -> RouteConfig {
        guard let backend else { throw BackendError(message: "本机后端尚未就绪。") }
        let payload = try JSONEncoder().encode(route)
        let data = try await backend.run(["route-save-stdin"], stdin: payload)
        let saved = try JSONDecoder().decode(RouteConfig.self, from: data)
        if let idx = routes.firstIndex(where: { $0.id == saved.id }) {
            routes[idx] = saved
        } else {
            routes.append(saved)
        }
        try? await ensureRouteProxyRunning()
        await routeProxy.reload()
        vaultSyncStore.noteRouteChanged(saved.id)
        statusMessage = "已保存路由方案「\(saved.name)」。"
        isStatusError = false
        return saved
    }

    func deleteRoute(_ routeID: String) async {
        guard let backend else { return }
        do {
            _ = try await backend.run(["route-delete", "--profile-id", routeID])
            routes.removeAll { $0.id == routeID }
            await routeProxy.reload()
            vaultSyncStore.noteRouteDeleted(routeID)
            if selectedProfileID == routeID {
                if let first = profiles.first {
                    await selectProfile(first)
                } else {
                    selectedProfileID = ""
                }
            }
            statusMessage = "已删除路由方案。"
            isStatusError = false
        } catch {
            setError(error.localizedDescription)
        }
    }

    func pinRouteUpstream(routeID: String, nodeID: String?) async {
        guard routeProxy.isRunning else { return }
        if let updated = await routeProxy.pinNode(routeID: routeID, nodeID: nodeID) {
            routeRuntimeStatus = updated
            statusMessage = nodeID == nil ? "已恢复路由自动优先级。" : "已热切上游节点，下一轮请求立即生效（无需重启终端）。"
            isStatusError = false
        }
    }

    func resetRouteCooldowns(routeID: String?) async {
        guard routeProxy.isRunning else { return }
        if let updated = await routeProxy.resetCooldowns(routeID: routeID) {
            routeRuntimeStatus = updated
            statusMessage = "已重置路由冷却状态。"
            isStatusError = false
        }
    }

    var selectedTerminal: TerminalSession? {
        terminalSessions.first { $0.id == selectedTerminalID }
    }

    func restoreTabLayout(at url: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/agent-workbench/workspace-tabs-v1.json")) {
        guard layoutURL == nil, terminalSessions.isEmpty else { return }
        do {
            tabLayout = try WorkspaceTabs.read(url)
            layoutURL = url
        } catch {
            setError("上次的标签记录无法读取，已保留原文件。")
        }
    }

    private func liveBookmark(_ session: TerminalSession) -> WorkspaceTab {
        if let thread = session.chat?.snapshot.thread_id ?? activity(session).transcript?.id, !thread.isEmpty {
            session.threadID = thread
            if let target = activity(session).watch?.target, target.id == thread {
                session.observedReference = target.history_ref
            }
        }
        return WorkspaceTab(id: session.id, client: session.client, workspace: session.workspace,
                            profileID: session.profileID, model: session.model, isGlobal: session.isGlobal,
                            title: session.bookmarkTitle, reference: session.sourceHistoryRef ?? session.observedReference ?? session.namedHistoryRef,
                            thread: session.threadID, conversation: session.chat != nil || conversationTabs.contains(session.id),
                            sshHost: session.sshHost)
    }

    // Persist small, changed snapshots at the time of the action, not on quit.
    // A sleeping tab never gets a TerminalSession, remote lease or PTY.
    private func checkpointTabs(_ edit: (inout WorkspaceTabs) -> Void = { _ in }) {
        var next = tabLayout
        for session in terminalSessions {
            let bookmark = liveBookmark(session)
            if let index = next.tabs.firstIndex(where: { $0.id == session.id }) { next.tabs[index] = bookmark }
            else { next.tabs.append(bookmark) }
        }
        edit(&next)
        if let selectedTerminalID { next.selected = selectedTerminalID }
        if !next.tabs.contains(where: { $0.id == next.selected }) { next.selected = next.tabs.first?.id }
        guard next != tabLayout else { return }
        tabLayout = next
        if let layoutURL {
            do { try next.write(layoutURL) }
            catch { setError("未能保存当前标签，请检查本机目录权限。") }
        }
    }

    private func addTerminal(_ session: TerminalSession, original: LocalHistoryEntry? = nil, replacing oldID: UUID? = nil,
                             select: Bool = true) {
        if let chat = session.chat {
            session.chatBinding = chat.$snapshot.map(\.thread_id).filter { !$0.isEmpty }.removeDuplicates()
                .sink { [weak self] _ in
                    // @Published delivers before the snapshot property has been updated.
                    Task { @MainActor in self?.checkpointTabs() }
                }
        }
        if let original {
            session.threadID = original.sessionID
            if original.custom_title == true { session.setTitle(original.title, reference: original.history_ref) }
        }
        let liveIDs = Set(terminalSessions.map(\.id))
        let slot = tabLayout.tabs.first { tab in
            if let oldID { return tab.id == oldID }
            guard let original, !liveIDs.contains(tab.id) else { return false }
            return tab.matches(original)
        }
        if let slot {
            if let title = slot.title, original?.custom_title != true {
                session.setTitle(title, reference: original?.history_ref)
            }
            if slot.conversation && session.client == .codex && session.chat == nil && oldID == nil {
                conversationTabs.insert(session.id)
            }
        }
        if let oldID, let index = terminalSessions.firstIndex(where: { $0.id == oldID }) {
            terminalSessions[index] = session
        } else {
            terminalSessions.append(session)
        }
        if select { selectTerminal(session.id, checkpoint: false) }
        checkpointTabs { layout in
            if let slot {
                layout.move(session.id, relativeTo: slot.id, after: false)
                layout.tabs.removeAll { $0.id == slot.id }
            }
        }
    }

    func closeTab(_ id: UUID) {
        if restoringTabID == id { restoringTabID = nil }
        if let session = terminalSessions.first(where: { $0.id == id }) { closeSession(session) }
        else { checkpointTabs { $0.tabs.removeAll { $0.id == id } } }
    }

    func selectTab(_ id: UUID) {
        guard restoringTabID != id else { return }
        restoringTabID = nil
        if terminalSessions.contains(where: { $0.id == id }) {
            selectTerminal(id)
            return
        }
        guard let tab = tabLayout.tabs.first(where: { $0.id == id }) else { return }
        if tab.sshHost != nil { showSSHSetup(tab); return }
        guard !isLoading, !installingApplicationUpdate, !isLoadingHistory else {
            setError("工作台正在准备，请稍后点击标签。")
            return
        }
        restoringTabID = id
        Task { await resumeTab(tab) }
    }

    private func resumeTab(_ tab: WorkspaceTab) async {
        defer { if restoringTabID == tab.id { restoringTabID = nil } }
        do {
            guard let backend else { throw BackendError(message: "本机后端尚未就绪。") }
            guard tab.isGlobal || tab.profileID == OfficialCodex.profile.id || profiles.contains(where: { $0.id == tab.profileID }) else {
                throw BackendError(message: "原调用配置已移除。标签已保留，可在历史中创建分支。")
            }
            let action = tab.isGlobal || tab.client == .agy ? "history-list-global" : "history-list"
            var arguments = [action, "--workspace", tab.workspace]
            if let thread = tab.thread { arguments += ["--session-id", thread] }
            if let ref = tab.reference { arguments += ["--history-ref", ref] }
            let rows = try await readDesktopHistory(arguments, client: tab.client)
            guard restoringTabID == tab.id else { return }
            guard tab.hasIdentity else {
                // An interrupted launch may never have written a native history.
                pickingTab = tab
                historyScope = "pickTab"
                historySessions = rows.filter { $0.isGlobal == tab.isGlobal && $0.profile_id == tab.profileID }
                historyError = historySessions.isEmpty ? "此标签尚无可识别的历史。可选择项目目录后新建会话。" : ""
                isHistoryPresented = true
                return
            }
            guard let entry = tab.resolve(rows) else {
                throw BackendError(message: "未找到唯一的原会话。请检查项目目录、历史归档和原配置，标签已保留。")
            }
            if !tab.isGlobal, tab.client != .agy {
                let command = OfficialCodex.owns(entry) ? "codex-official-launch" : "history-resume-original"
                _ = try await backend.run([command, "--check-resume", "--client", entry.client, "--workspace", entry.workspace,
                                           "--history-ref", entry.history_ref, "--session-id", entry.sessionID])
            }
            guard restoringTabID == tab.id, !installingApplicationUpdate else { return }
            restoreOriginal(entry)
            if selectedTerminal?.owns(entry) == true, tabLayout.tabs.contains(where: { $0.id == tab.id }) {
                closeTab(tab.id)
            }
        } catch {
            if restoringTabID == tab.id { setError(error.localizedDescription) }
        }
    }

    func selectTerminal(_ id: UUID?) {
        selectTerminal(id, checkpoint: true)
    }

    private func selectTerminal(_ id: UUID?, checkpoint: Bool) {
        restoringTabID = nil
        if let id { markViewed(id) }
        guard selectedTerminalID != id else { return }
        selectedTerminal?.control.setSelected(false)
        selectedTerminalID = id
        if let id { selectedTerminal?.control.setSelected(!conversationTabs.contains(id) || interactiveTabs.contains(id)) }
        if checkpoint { checkpointTabs() }
    }

    func showConversation(_ visible: Bool, for session: TerminalSession) {
        guard selectedTerminal === session, session.client == .codex, session.chat == nil else { return }
        interactiveTabs.remove(session.id)
        session.control.setSelected(!visible)
        if visible {
            conversationTabs.insert(session.id)
            Task { await refreshActivities() }
        } else {
            conversationTabs.remove(session.id)
        }
        markViewed(session.id)
        checkpointTabs()
    }

    func showInteraction(_ visible: Bool, for session: TerminalSession) {
        guard selectedTerminal === session, session.chat == nil, session.client == .codex,
              conversationTabs.contains(session.id), !visible || session.isRunning else { return }
        if visible { interactiveTabs.insert(session.id) }
        else { interactiveTabs.remove(session.id) }
        session.control.setSelected(visible)
    }

    var viewingConversation: Bool {
        guard let session = selectedTerminal else { return false }
        return session.chat != nil || conversationTabs.contains(session.id)
    }

    func replyInTerminal(_ session: TerminalSession, thread: String,
                         resume: TerminalConversation.PausedInput? = nil, steer: String? = nil) async {
        guard selectedTerminal === session, conversationTabs.contains(session.id),
              activity(session).transcript?.id == thread,
              !session.control.replay.hasRemoteControl,
              let terminal = TranscriptRequest(session) else { return }
        if let steer {
            let current = activity(session)
            guard current.phase == .working, current.watch?.target.live == true,
                  current.transcript?.snapshot.activeTurnID == steer else { return }
        }
        await session.conversation.submit(to: terminal, thread: thread, resume: resume, steer: steer) { [backend] request in
            guard let backend else { throw BackendError(message: "后端尚未就绪。") }
            let action = resume == nil ? "codex-queue-stdin" : "codex-queue-start-stdin"
            let data = try await backend.run([action], stdin: JSONEncoder().encode(request))
            return try JSONDecoder().decode(TerminalConversation.Receipt.self, from: data)
        }
    }

    func activity(_ session: TerminalSession) -> SessionActivity {
        activities[session.id] ?? SessionActivity()
    }

    func markViewed(_ id: UUID) {
        if activities[id]?.unread == true { activities[id]?.unread = false }
    }

    var visibleTranscript: TranscriptWatch? {
        guard let session = selectedTerminal, conversationTabs.contains(session.id),
              let watch = activity(session).watch, TranscriptRequest(session)?.pid == watch.pid else { return nil }
        return watch
    }

    func followVisibleTranscript() async {
        guard let watch = visibleTranscript else { return }
        await transcriptMonitor.follow(watch) { [weak self] transcript in
            guard let self, !Task.isCancelled, self.visibleTranscript == watch,
                  let session = self.selectedTerminal else { return }
            var item = self.activity(session)
            guard transcript != item.transcript else { return }
            item.update(transcript, openedAt: session.openedAt, viewed: NSApp?.isActive == true)
            if let transcript { session.conversation.observe(transcript) }
            else { item.watch = nil }
            self.activities[session.id] = item
        }
    }

    func refreshActivities() async {
        guard !refreshingActivities else { return }
        refreshingActivities = true
        defer { refreshingActivities = false }
        let requests = terminalSessions.compactMap { session -> TranscriptRequest? in
            guard var request = TranscriptRequest(session) else { return nil }
            if (selectedTerminal === session && conversationTabs.contains(session.id))
                || session.control.replay.hasRemoteControl {
                request.checkInteraction = true
            }
            return request
        }
        var targets: [String: TranscriptTarget] = [:]
        if let backend, !requests.isEmpty,
           let data = try? await backend.run(["codex-transcripts-stdin"], stdin: JSONEncoder().encode(requests)) {
            targets = (try? JSONDecoder().decode([String: TranscriptTarget].self, from: data)) ?? [:]
        }
        let snapshots = await transcriptMonitor.read(targets)
        guard !Task.isCancelled else { return }
        var next = activities
        for session in terminalSessions where session.isRunning {
            let key = session.id.uuidString
            var item = activity(session)
            if let chat = session.chat {
                item.update(chat, viewed: selectedTerminalID == session.id && NSApp?.isActive == true)
                next[session.id] = item
                continue
            }
            let pid = requests.first { $0.instance == key }?.pid
            let verified = pid != nil && session.control.existingView?.process.shellPid == pid
            item.update(verified ? snapshots[key] : nil, openedAt: session.openedAt,
                        viewed: selectedTerminalID == session.id && NSApp?.isActive == true)
            if let transcript = item.transcript, let pid, let target = targets[key] {
                item.watch = TranscriptWatch(instance: session.id, pid: pid, target: target)
                session.conversation.observe(transcript)
            } else {
                item.watch = nil
            }
            item.remote = session.control.replay.hasRemoteControl
            item.output = session.control.replay.lastOutputAt
            next[session.id] = item
        }
        let appActive = NSApp?.isActive == true
        var shouldRefreshTitles = false
        for session in terminalSessions {
            let previous = activities[session.id] ?? SessionActivity()
            let current = next[session.id] ?? previous
            let prevReply = previous.transcript?.snapshot.messages.last(where: { $0.role == .assistant })?.id
            let currReply = current.transcript?.snapshot.messages.last(where: { $0.role == .assistant })?.id
            if session.customTitle == nil,
               (prevReply != currReply || (previous.phase == .working && current.phase != .working)) {
                shouldRefreshTitles = true
            }
            let isForeground = selectedTerminalID == session.id && appActive
            if let event = SessionAlertEvent.detect(previous: previous, current: current,
                                                    running: session.isRunning, isForeground: isForeground) {
                let label = session.customTitle ?? session.autoTitle ?? (session.workspace as NSString).lastPathComponent
                notifier.post(sessionID: session.id, label: label, event: event)
            }
        }
        if next != activities { activities = next }
        checkpointTabs()
        if shouldRefreshTitles {
            Task { await refreshNavigator() }
        }
        if Date().timeIntervalSince(lastReferenceScan) >= 6 {
            lastReferenceScan = Date()
            await bindUnidentifiedTerminals()
        }
    }

    private func bindUnidentifiedTerminals() async {
        guard let backend else { return }
        for client in [ClientKind.claude, .agy] {
            let pending = terminalSessions.compactMap { session -> (TerminalSession, Int32)? in
                guard session.isRunning, session.sshHost == nil, session.client == client, !liveBookmark(session).hasIdentity,
                      let pid = session.control.existingView?.process.shellPid, pid > 1 else { return nil }
                return (session, pid)
            }
            guard !pending.isEmpty,
                  let data = try? await backend.run(["terminal-tab-refs-stdin", "--client", client.rawValue],
                                                    stdin: JSONEncoder().encode(pending.map(\.1))),
                  let refs = try? JSONDecoder().decode([String: String].self, from: data) else { continue }
            for (session, pid) in pending where session.isRunning && session.control.existingView?.process.shellPid == pid {
                if let ref = refs[String(pid)], ref != session.forkSourceRef { session.observedReference = ref }
            }
            checkpointTabs()
        }
    }

    func moveTerminal(_ id: UUID, to targetIndex: Int) {
        guard let sourceIndex = terminalSessions.firstIndex(where: { $0.id == id }) else { return }
        let destination = max(0, min(targetIndex, terminalSessions.count - 1))
        guard sourceIndex != destination else { return }
        moveTerminal(id, relativeTo: terminalSessions[destination].id, after: sourceIndex < destination)
    }

    func moveTerminal(_ id: UUID, relativeTo target: UUID, after: Bool) {
        checkpointTabs { $0.move(id, relativeTo: target, after: after) }
        let live = Dictionary(uniqueKeysWithValues: terminalSessions.map { ($0.id, $0) })
        terminalSessions = tabLayout.tabs.compactMap { live[$0.id] }
    }

    var agentRunning: Bool { terminalSessions.contains(where: \.isRunning) }

    var runningSessionCount: Int { terminalSessions.filter(\.isRunning).count }

    @Published var installingApplicationUpdate = false

    var supportsChat: Bool { activeClient == .codex && !usesSystemCLI && sessionMode == .new }

    var canLaunch: Bool {
        guard !installingApplicationUpdate, !isFindingRecentSession, !workspace.isEmpty, FileManager.default.fileExists(atPath: workspace) else { return false }
        if usesSystemCLI { return true }
        if launchScope == .official { return usesOfficialCodex && officialStatus == .signedIn && officialAction == nil }
        return selectedProfile != nil && !selectedModel.isEmpty && !isLoadingModels
    }

    var filteredModels: [String] {
        models.filter { item in
            let matchesSearch = modelSearch.isEmpty || item.localizedCaseInsensitiveContains(modelSearch)
            let matchesFilter: Bool
            switch modelFilter {
            case .all: matchesFilter = true
            case .favorites: matchesFilter = isFavorite(item)
            case .codingNames: matchesFilter = Self.hasNameHint(item, terms: ["code", "coder", "coding", "devstral", "codestral", "kimi", "deepseek", "qwen", "glm", "minimax", "claude", "gpt"])
            case .visionNames: matchesFilter = Self.hasNameHint(item, terms: ["vision", "-vl", "_vl", "visual", "multimodal"])
            case .imageNames: matchesFilter = Self.hasNameHint(item, terms: ["image", "dall-e", "dalle", "flux", "imagen", "seedream", "nano-banana", "stable-diffusion"])
            }
            return matchesSearch && matchesFilter
        }
    }

    private static func hasNameHint(_ model: String, terms: [String]) -> Bool {
        let identifier = model.lowercased()
        return terms.contains { identifier.contains($0) }
    }

    private func favoriteKey(_ model: String) -> String {
        "\(activeClient.rawValue)|\(selectedProfileID)|\(model)"
    }

    func isFavorite(_ model: String) -> Bool {
        favoriteKeys.contains(favoriteKey(model))
    }

    func toggleFavorite(_ model: String) {
        var favorites = favoriteKeys
        let key = favoriteKey(model)
        if favorites.contains(key) { favorites.remove(key) } else { favorites.insert(key) }
        favoriteKeys = favorites
        UserDefaults.standard.set(Array(favorites).sorted(), forKey: "models.favorite")
    }

    func showGatewaySettings(for profile: KeyProfile? = nil) {
        editingProfile = profile ?? selectedProfile
        profileNameDraft = editingProfile?.name ?? ""
        gatewayDraft = editingProfile?.gateway ?? defaultGateway
        modelCatalogURLDraft = editingProfile?.model_catalog_url ?? ""
        sharedModelCatalogDraft = modelCatalogURLDraft.isEmpty
        readModelsOnSave = false
        gatewaySettingsError = ""
        isGatewaySettingsPresented = true
    }

    func showTerminalAppearance() {
        isTerminalAppearancePresented = true
    }

    func saveGateway(replacement: String? = nil) async {
        guard let backend, !isSavingGateway else { return }
        isSavingGateway = true
        gatewaySettingsError = ""
        defer { isSavingGateway = false }
        do {
            let profileID = editingProfile?.id
            let oldCatalogURL = editingProfile?.model_catalog_url ?? ""
            var fields: [String: Any] = ["url": gatewayDraft, "name": profileNameDraft,
                "model_catalog_url": sharedModelCatalogDraft ? "" : modelCatalogURLDraft, "read_models": readModelsOnSave]
            let action: [String]
            if let replacement, let profileID {
                fields["key"] = replacement
                fields["url"] = editingProfile?.gateway ?? defaultGateway
                fields["model_catalog_url"] = oldCatalogURL
                action = ["replace-profile-key-stdin", "--profile-id", profileID]
            } else if let profileID, profileID != "free" {
                action = ["set-profile-gateway-stdin", "--profile-id", profileID]
            } else {
                action = ["set-gateway-stdin"]
            }
            let data = try await backend.run(action, stdin: JSONSerialization.data(withJSONObject: fields))
            let saved = try JSONDecoder().decode(GatewayUpdateResponse.self, from: data)
            let value = saved.gateway
            if profileID == nil || profileID == "free" { defaultGateway = value }
            if let profileID, let index = profiles.firstIndex(where: { $0.id == profileID }) {
                profiles[index] = KeyProfile(id: profileID, name: saved.name ?? profiles[index].name,
                                             gateway: value, model_catalog_url: saved.model_catalog_url)
                if profileID != "free" {
                    vaultSyncStore.noteProfileChanged(profileID)
                }
            }
            let catalog = saved.model_catalog_url ?? ""
            let cached = modelCatalog.entry(profile: profileID ?? "", gateway: value, catalogURL: catalog)
            let fetched = saved.models ?? []
            let newModels = fetched.isEmpty ? (replacement == nil ? cached.models : []) : fetched
            if let profileID {
                modelCatalog.remember(profile: profileID, gateway: value, catalogURL: catalog,
                                      selected: cached.selected, models: newModels, effortLevels: saved.effort_levels ?? [:])
            }
            if profileID == selectedProfile?.id {
                let changed = gateway != value || oldCatalogURL != catalog
                gateway = value
                if changed || replacement != nil || readModelsOnSave {
                    modelRequestID = nil
                    isLoadingModels = false
                    models = newModels
                    if changed { selectedModel = cached.selected }
                    if selectedModel.isEmpty { selectedModel = newModels.first ?? "" }
                    modelLoadError = readModelsOnSave ? saved.catalog_notice ?? "" : ""
                    isUsingCachedModels = !readModelsOnSave && !models.isEmpty
                    resetPricing()
                }
            }
            isGatewaySettingsPresented = false
            statusMessage = replacement == nil ? "配置已保存；已运行终端保留原配置。" : "已更换 Key；已运行终端仍使用原 Key。"
            isStatusError = false
            if readModelsOnSave && profileID == "free" && selectedProfileID == "free" && replacement == nil {
                await loadModels(for: selectedProfileID)
            }
        } catch {
            gatewaySettingsError = error.localizedDescription
            setError(error.localizedDescription)
        }
    }

    func load() async {
        do {
            let client = try BackendClient()
            backend = client
            let data = try await client.run(["gui-state"])
            let state = try JSONDecoder().decode(GatewayState.self, from: data)
            defaultGateway = state.gateway
            gateway = state.gateway
            profiles = state.profiles
            routes = state.routes ?? []
            vaultSyncStatus = vaultSyncStore.status()
            if !routes.isEmpty {
                Task { try? await ensureRouteProxyRunning() }
            }
            let gateways = Dictionary(profiles.map { ($0.id, $0.gateway ?? state.gateway) }, uniquingKeysWith: { first, _ in first })
            let scoped = ReasoningEffort.scoped(reasoningPreferences, gateways: gateways, protocols: agyProtocols)
            if scoped != reasoningPreferences {
                reasoningPreferences = scoped
                reasoningDefaults.set(scoped, forKey: "reasoning.preferences")
            }
            workspaces = state.workspaces
            Task { await refreshNavigator() }

            let last = state.last_launch
            if let last, profileOrRoute(id: last.profile_id) != nil {
                if UserDefaults.standard.string(forKey: "client.kind") == nil {
                    activeClient = ClientKind(rawValue: last.client ?? "claude") ?? .claude
                }
                selectedProfileID = last.profile_id
                gateway = selectedProfile?.gateway ?? defaultGateway
                workspace = last.workspace
                selectedModel = last.model
            } else {
                selectedProfileID = profiles.first?.id ?? ""
                workspace = state.workspaces.first ?? NSHomeDirectory()
            }
            if let profileGateway = selectedProfile?.gateway { gateway = profileGateway }
            // Resolve TCC permissions before model catalog and usage requests.
            // A first-run screen prompt should not wait for a slow gateway.
            await prepareSystemPermissions()
            isLoading = false
            if usesOfficialCodex {
                if let directory = reasoningDefaults.string(forKey: "codex.official.workspace"),
                   FileManager.default.fileExists(atPath: directory) { workspace = directory }
                await manageOfficialCodex(.status)
            } else if !selectedProfileID.isEmpty {
                await loadModels(for: selectedProfileID)
            } else {
                statusMessage = "添加 API 网关配置或登录 Codex 官方账号后开始使用。"
            }
            await refreshUsage()
        } catch {
            isLoading = false
            setError(error.localizedDescription)
        }
    }

    func refreshUsage() async {
        guard let backend, !isLoadingUsage else { return }
        isLoadingUsage = true
        defer { isLoadingUsage = false }
        do {
            let data = try await backend.run(["usage"])
            usage = try JSONDecoder().decode(UsageSnapshot.self, from: data)
            usageError = ""
        } catch {
            usageError = "用量读取失败；保留上次结果"
        }
    }

    func refreshPricing(force: Bool = false) async {
        guard let backend, !selectedProfileID.isEmpty, !isLoadingPricing else { return }
        if !force, let lastPricingRefresh, Date().timeIntervalSince(lastPricingRefresh) < 300 { return }
        let profileID = selectedProfileID, requestGateway = gateway, request = UUID()
        pricingRequest = request
        isLoadingPricing = true
        defer { if pricingRequest == request { isLoadingPricing = false } }
        do {
            let data = try await backend.run(["profile-pricing", "--profile-id", profileID] + (force ? ["--force"] : []))
            let snapshot = try JSONDecoder().decode(ModelPricingSnapshot.self, from: data)
            guard pricingRequest == request, selectedProfileID == profileID, gateway == requestGateway,
                  snapshot.gateway == requestGateway else { return }
            modelPricing = snapshot
            pricingError = ""
            lastPricingRefresh = Date()
            await refreshUsage()
        } catch {
            guard pricingRequest == request, selectedProfileID == profileID else { return }
            pricingError = "价格刷新失败，保留缓存；可指定公开价格来源。"
            lastPricingRefresh = Date()
        }
    }

    func savePricingSource(_ url: String) async {
        guard let backend, !isLoadingPricing else { return }
        let profileID = selectedProfileID, requestGateway = gateway, request = UUID()
        pricingRequest = request
        isLoadingPricing = true
        defer { if pricingRequest == request { isLoadingPricing = false } }
        do {
            let payload = try JSONSerialization.data(withJSONObject: ["url": url])
            let data = try await backend.run(["save-pricing-source-stdin", "--profile-id", profileID], stdin: payload)
            guard pricingRequest == request, selectedProfileID == profileID, gateway == requestGateway else { return }
            modelPricing = try JSONDecoder().decode(ModelPricingSnapshot.self, from: data)
            pricingError = ""
            lastPricingRefresh = Date()
            await refreshUsage()
        } catch {
            guard pricingRequest == request, selectedProfileID == profileID else { return }
            pricingError = "公开地址校验失败，未改变价格来源。"
        }
    }

    private func resetPricing() {
        pricingRequest = nil
        modelPricing = nil
        pricingError = ""
        isLoadingPricing = false
        lastPricingRefresh = nil
    }

    func selectProfile(_ profile: KeyProfile) async {
        guard selectedProfileID != profile.id else {
            if models.isEmpty || !modelLoadError.isEmpty { await loadModels(for: profile.id) }
            return
        }
        selectedProfileID = profile.id
        gateway = profile.gateway ?? defaultGateway
        let cached = modelCatalog.entry(profile: profile.id, gateway: gateway, catalogURL: profile.model_catalog_url ?? "")
        models = cached.models
        selectedModel = cached.selected
        modelLoadError = ""
        isUsingCachedModels = !models.isEmpty
        resetPricing()
        await loadModels(for: profile.id)
    }

    func loadModels(for profileID: String) async {
        guard profileID == selectedProfileID, backend != nil || modelLoader != nil else { return }
        let requestGateway = gateway
        let requestCatalogURL = selectedProfile?.model_catalog_url ?? ""
        let requestID = UUID()
        modelRequestID = requestID
        let cached = modelCatalog.entry(profile: profileID, gateway: requestGateway, catalogURL: requestCatalogURL)
        if models.isEmpty { models = cached.models }
        if selectedModel.isEmpty { selectedModel = cached.selected }
        isUsingCachedModels = !models.isEmpty
        modelLoadError = ""
        isLoadingModels = true
        defer {
            if modelRequestID == requestID { isLoadingModels = false }
        }
        do {
            let response: ModelResponse
            if let modelLoader { response = try await modelLoader(profileID) }
            else {
                let data = try await backend!.run(["profile-models", "--profile-id", profileID])
                response = try JSONDecoder().decode(ModelResponse.self, from: data)
            }
            guard modelRequestID == requestID, selectedProfileID == profileID, gateway == requestGateway,
                  (selectedProfile?.model_catalog_url ?? "") == requestCatalogURL else { return }
            let fetched = Array(Set(response.models.filter { !$0.isEmpty })).sorted()
            if !fetched.isEmpty { models = fetched }
            modelLoadError = response.catalog_notice ?? (fetched.isEmpty ? "网关返回了空模型列表；可手动填写模型 ID。" : "")
            if let responseGateway = response.gateway { gateway = responseGateway }
            if selectedModel.isEmpty {
                selectedModel = models.first ?? ""
            }
            modelCatalog.remember(profile: profileID, gateway: gateway, catalogURL: requestCatalogURL, selected: selectedModel, models: models, effortLevels: response.effort_levels ?? [:])
            isUsingCachedModels = fetched.isEmpty && !models.isEmpty
            isLoadingModels = false
            statusMessage = modelLoadError.isEmpty ? "\(models.count) 个可用模型" : modelLoadError
            isStatusError = false
            await refreshUsage()
        } catch {
            guard modelRequestID == requestID, selectedProfileID == profileID, gateway == requestGateway,
                  (selectedProfile?.model_catalog_url ?? "") == requestCatalogURL else { return }
            modelLoadError = error.localizedDescription
            isUsingCachedModels = !models.isEmpty || !selectedModel.isEmpty
            setError("模型列表读取失败：\(modelLoadError)" + (isUsingCachedModels ? " 已保留上次模型选择。" : " 请重试或切换调用配置。"))
        }
    }

    func addProfile(name: String, key: String, gateway profileGateway: String, readModels: Bool = true, modelCatalogURL: String = "") async -> Bool {
        guard let backend else {
            addProfileError = "本机后端尚未就绪。"
            return false
        }
        isAddingProfile = true
        addProfileError = ""
        addProfileStatus = readModels ? "正在读取模型列表…" : "正在保存配置…"
        do {
            let payload = try JSONSerialization.data(withJSONObject: ["name": name, "key": key, "gateway": profileGateway, "read_models": readModels, "model_catalog_url": modelCatalogURL])
            let data = try await backend.run(["add-profile-stdin"], stdin: payload)
            let added = try JSONDecoder().decode(AddedProfile.self, from: data)
            vaultSyncStore.noteProfileChanged(added.id)
            try await refreshProfiles()
            selectedProfileID = added.id
            gateway = added.gateway
            models = added.models
            selectedModel = models.first ?? ""
            modelLoadError = added.catalog_notice ?? ""
            isUsingCachedModels = false
            modelCatalog.remember(profile: added.id, gateway: gateway, catalogURL: selectedProfile?.model_catalog_url ?? "", selected: selectedModel, models: models, effortLevels: added.effort_levels ?? [:])
            resetPricing()
            addProfileStatus = "已保存；" + (modelLoadError.isEmpty ? "找到 \(added.model_count) 个模型，未发起推理。" : modelLoadError)
            statusMessage = addProfileStatus
            isStatusError = false
            isAddingProfile = false
            return true
        } catch {
            addProfileError = error.localizedDescription
            addProfileStatus = ""
            isAddingProfile = false
            return false
        }
    }

    func deleteProfile(_ profile: KeyProfile) async {
        guard profile.id != "free", !isDeletingProfile, let backend else { return }
        isDeletingProfile = true
        defer { isDeletingProfile = false }
        let activeSessions = terminalSessions.filter { $0.isRunning && $0.profileID == profile.id }.count
        do {
            let data = try await backend.run(["remove-profile", "--profile-id", profile.id])
            let result = try JSONDecoder().decode(RemovedProfile.self, from: data)
            guard result.removed, result.id == profile.id else {
                throw BackendError(message: "本机没有确认删除这把 Key。")
            }
            vaultSyncStore.noteProfileDeleted(profile.id)
            try await refreshProfiles()
            let prefixes = ClientKind.allCases.map { "\($0.rawValue)|\(profile.id)|" }
            favoriteKeys = favoriteKeys.filter { key in !prefixes.contains(where: key.hasPrefix) }
            UserDefaults.standard.set(Array(favoriteKeys).sorted(), forKey: "models.favorite")
            if selectedProfileID == profile.id {
                selectedProfileID = profiles.first?.id ?? ""
                selectedModel = ""
                gateway = selectedProfile?.gateway ?? defaultGateway
                models = []
                resetPricing()
                if !selectedProfileID.isEmpty {
                    await loadModels(for: selectedProfileID)
                }
            }
            let runningNotice = activeSessions == 0
                ? ""
                : " 已启动的 \(activeSessions) 个终端仍可能持有该 Key，结束终端后凭据才会从进程中释放。"
            statusMessage = "已删除调用配置「\(result.name)」及其本机 Key；历史对话已保留。\(runningNotice)"
            isStatusError = false
        } catch {
            setError(error.localizedDescription)
        }
    }

    private func refreshProfiles() async throws {
        guard let backend else { return }
        let data = try await backend.run(["gui-state"])
        let state = try JSONDecoder().decode(GatewayState.self, from: data)
        profiles = state.profiles
        routes = state.routes ?? routes
        workspaces = state.workspaces
    }

    // MARK: - Multi-Device E2EE Vault Sync

    private struct LocalVaultSnapshot: Codable {
        var profiles: [SyncedProfile]
        var routes: [SyncedRoute]
    }

    private func exportLocalVaultPayload(settings: VaultSyncSettings) async throws -> VaultPayload {
        guard let backend else { throw VaultSyncError(message: "本机后端尚未就绪。") }
        let data = try await backend.run(["vault-snapshot-export"])
        let raw = try JSONDecoder().decode(LocalVaultSnapshot.self, from: data)
        let now = Int(Date().timeIntervalSince1970)
        let profiles = raw.profiles.map { item -> SyncedProfile in
            var copy = item
            copy.updated_at = settings.profile_timestamps[item.id] ?? now
            return copy
        }
        let routes = raw.routes.map { item -> SyncedRoute in
            var copy = item
            copy.updated_at = settings.route_timestamps[item.id] ?? now
            return copy
        }
        return VaultPayload(
            schema: 1,
            updated_at: now,
            profiles: profiles,
            routes: routes,
            deleted_profiles: settings.deleted_profiles,
            deleted_routes: settings.deleted_routes
        )
    }

    private func applyMergedVaultPayload(_ merged: VaultPayload, settings: inout VaultSyncSettings) async throws {
        guard let backend else { throw VaultSyncError(message: "本机后端尚未就绪。") }
        let snapshot = LocalVaultSnapshot(profiles: merged.profiles, routes: merged.routes)
        let input = try JSONEncoder().encode(snapshot)
        _ = try await backend.run(["vault-snapshot-apply-stdin"], stdin: input)

        let now = Int(Date().timeIntervalSince1970)
        settings.profile_timestamps = Dictionary(uniqueKeysWithValues: merged.profiles.map {
            ($0.id, $0.updated_at > 0 ? $0.updated_at : now)
        })
        settings.route_timestamps = Dictionary(uniqueKeysWithValues: merged.routes.map {
            ($0.id, $0.updated_at > 0 ? $0.updated_at : now)
        })
        settings.deleted_profiles = merged.deleted_profiles
        settings.deleted_routes = merged.deleted_routes

        try await refreshProfiles()
        if !routes.isEmpty {
            try? await ensureRouteProxyRunning()
            await routeProxy.reload()
        }
        if !selectedProfileID.isEmpty && profileOrRoute(id: selectedProfileID) == nil {
            selectedProfileID = profiles.first?.id ?? ""
        } else if selectedProfileID.isEmpty, let first = profiles.first {
            selectedProfileID = first.id
        }
    }

    func connectVaultSyncGitHub(token: String, passphrase: String, gistId: String = "") async throws -> String {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPass = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanPass.count >= 6 else {
            throw VaultSyncError(message: "端到端同步口令至少需要 6 位字符，用于本地加密 API Key")
        }
        let login = try await VaultTransport.verifyGitHubToken(token: cleanToken)
        var settings = vaultSyncStore.loadSettings()
        settings.provider = "github_gist"
        settings.github_login = login
        settings.gist_id = gistId.trimmingCharacters(in: .whitespacesAndNewlines)
        try vaultSyncStore.writeSecret("github_token", value: cleanToken)
        try vaultSyncStore.writeSecret("passphrase", value: cleanPass)
        try vaultSyncStore.saveSettings(settings)
        vaultSyncStatus = vaultSyncStore.status()
        return try await runVaultSync(direction: .merge, passphraseOverride: cleanPass)
    }

    func connectVaultSyncWebDav(url: String, username: String, password: String, passphrase: String, allowInsecureLan: Bool) async throws -> String {
        let cleanPass = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanPass.count >= 6 else {
            throw VaultSyncError(message: "端到端同步口令至少需要 6 位字符，用于本地加密 API Key")
        }
        let validUrl = try VaultTransport.validateWebDavURL(url, allowInsecureLan: allowInsecureLan)
        var settings = vaultSyncStore.loadSettings()
        settings.provider = "webdav"
        settings.webdav_url = validUrl.absoluteString
        settings.webdav_user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.allow_insecure_lan = allowInsecureLan
        try vaultSyncStore.writeSecret("webdav_password", value: password)
        try vaultSyncStore.writeSecret("passphrase", value: cleanPass)
        try vaultSyncStore.saveSettings(settings)
        vaultSyncStatus = vaultSyncStore.status()
        return try await runVaultSync(direction: .merge, passphraseOverride: cleanPass)
    }

    func runVaultSync(direction: VaultSyncDirection, passphraseOverride: String? = nil) async throws -> String {
        var settings = vaultSyncStore.loadSettings()
        let pass = passphraseOverride?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? vaultSyncStore.readSecret("passphrase")
        guard let pass else {
            throw VaultSyncError(message: "请先输入端到端同步口令")
        }
        let local = try await exportLocalVaultPayload(settings: settings)
        let remoteEnvelope: VaultEnvelope?
        switch settings.provider {
        case "github_gist":
            guard let token = vaultSyncStore.readSecret("github_token") else {
                throw VaultSyncError(message: "未找到 GitHub 登录凭据，请重新登录")
            }
            let (discoveredId, env) = try await VaultTransport.githubPull(token: token, gistId: settings.gist_id)
            if let discoveredId { settings.gist_id = discoveredId }
            remoteEnvelope = env
        case "webdav":
            let password = vaultSyncStore.readSecret("webdav_password") ?? ""
            remoteEnvelope = try await VaultTransport.webdavPull(
                url: settings.webdav_url,
                user: settings.webdav_user,
                password: password,
                allowInsecureLan: settings.allow_insecure_lan
            )
        default:
            throw VaultSyncError(message: "尚未配置多端同步，请先登录 GitHub 或配置 WebDAV")
        }

        let remotePayload: VaultPayload
        if let env = remoteEnvelope {
            remotePayload = try VaultCrypto.decryptPayload(env, passphrase: pass)
        } else if direction == .pull {
            throw VaultSyncError(message: "远端保险库为空，尚未推送过配置")
        } else {
            remotePayload = VaultPayload()
        }

        let (merged, summary) = VaultMerger.merge(local: local, remote: remotePayload, direction: direction)
        try await applyMergedVaultPayload(merged, settings: &settings)

        if direction != .pull {
            let encrypted = try VaultCrypto.encryptPayload(merged, passphrase: pass)
            switch settings.provider {
            case "github_gist":
                guard let token = vaultSyncStore.readSecret("github_token") else {
                    throw VaultSyncError(message: "未找到 GitHub 登录凭据")
                }
                settings.gist_id = try await VaultTransport.githubPush(
                    token: token,
                    gistId: settings.gist_id.nilIfEmpty,
                    envelope: encrypted
                )
            case "webdav":
                let password = vaultSyncStore.readSecret("webdav_password") ?? ""
                try await VaultTransport.webdavPush(
                    url: settings.webdav_url,
                    user: settings.webdav_user,
                    password: password,
                    allowInsecureLan: settings.allow_insecure_lan,
                    envelope: encrypted
                )
            default:
                break
            }
        }

        let message = summary.formattedZh(direction: direction)
        settings.last_synced_at = Int(Date().timeIntervalSince1970)
        settings.last_sync_summary = message
        try vaultSyncStore.saveSettings(settings)
        vaultSyncStatus = vaultSyncStore.status()
        statusMessage = message
        isStatusError = false
        return message
    }

    func disconnectVaultSync() {
        var settings = vaultSyncStore.loadSettings()
        settings.provider = ""
        settings.github_login = ""
        settings.gist_id = ""
        settings.webdav_url = ""
        settings.webdav_user = ""
        settings.allow_insecure_lan = false
        settings.last_sync_summary = "已退出多端同步（本机配置与 Key 完整保留）"
        vaultSyncStore.clearSecret("github_token")
        vaultSyncStore.clearSecret("webdav_password")
        vaultSyncStore.clearSecret("passphrase")
        try? vaultSyncStore.saveSettings(settings)
        vaultSyncStatus = vaultSyncStore.status()
        statusMessage = settings.last_sync_summary
        isStatusError = false
    }

    func makeVaultPairingCode(includePassphrase: Bool) throws -> String {
        let settings = vaultSyncStore.loadSettings()
        let pass = includePassphrase ? (vaultSyncStore.readSecret("passphrase") ?? "") : ""
        let bundle: VaultPairingBundle
        switch settings.provider {
        case "github_gist":
            guard let token = vaultSyncStore.readSecret("github_token") else {
                throw VaultSyncError(message: "请先登录 GitHub 同步，再生成跨设备同步码")
            }
            bundle = VaultPairingBundle(
                v: 1,
                provider: "github_gist",
                github_token: token,
                gist_id: settings.gist_id,
                passphrase: pass
            )
        case "webdav":
            let password = vaultSyncStore.readSecret("webdav_password") ?? ""
            bundle = VaultPairingBundle(
                v: 1,
                provider: "webdav",
                webdav_url: settings.webdav_url,
                webdav_user: settings.webdav_user,
                webdav_password: password,
                allow_insecure_lan: settings.allow_insecure_lan,
                passphrase: pass
            )
        default:
            throw VaultSyncError(message: "尚未启用多端同步")
        }
        return try VaultCrypto.encodePairingCode(bundle)
    }

    func applyVaultPairingCode(_ code: String, passphrase: String?) async throws -> String {
        let bundle = try VaultCrypto.decodePairingCode(code)
        let effectivePass = passphrase?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? bundle.passphrase.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        guard let effectivePass else {
            throw VaultSyncError(message: "该同步码未包含口令，请同时输入你的端到端同步口令")
        }
        switch bundle.provider {
        case "github_gist":
            return try await connectVaultSyncGitHub(token: bundle.github_token, passphrase: effectivePass, gistId: bundle.gist_id)
        case "webdav":
            return try await connectVaultSyncWebDav(
                url: bundle.webdav_url,
                username: bundle.webdav_user,
                password: bundle.webdav_password,
                passphrase: effectivePass,
                allowInsecureLan: bundle.allow_insecure_lan
            )
        default:
            throw VaultSyncError(message: "不支持的同步后端")
        }
    }

    func exportEncryptedVault(passphrase: String) async throws -> String {
        let cleanPass = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanPass.count >= 6 else {
            throw VaultSyncError(message: "导出备份口令至少需要 6 位字符")
        }
        let settings = vaultSyncStore.loadSettings()
        let payload = try await exportLocalVaultPayload(settings: settings)
        let env = try VaultCrypto.encryptPayload(payload, passphrase: cleanPass)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(data: try encoder.encode(env), encoding: .utf8) ?? "{}"
    }

    func importEncryptedVault(envelopeJSON: String, passphrase: String, direction: VaultSyncDirection) async throws -> String {
        let cleanPass = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        let env = try JSONDecoder().decode(VaultEnvelope.self, from: Data(envelopeJSON.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        let remote = try VaultCrypto.decryptPayload(env, passphrase: cleanPass)
        var settings = vaultSyncStore.loadSettings()
        let local = try await exportLocalVaultPayload(settings: settings)
        let (merged, summary) = VaultMerger.merge(local: local, remote: remote, direction: direction)
        try await applyMergedVaultPayload(merged, settings: &settings)
        let message = summary.formattedZh(direction: direction)
        settings.last_sync_summary = message
        try? vaultSyncStore.saveSettings(settings)
        vaultSyncStatus = vaultSyncStore.status()
        statusMessage = message
        isStatusError = false
        return message
    }

    func chooseWorkspace() {
        let panel = NSOpenPanel()
        panel.title = "选择工作目录"
        panel.message = "\(activeClient.title) 将从所选目录启动。"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            setWorkspace(url.standardizedFileURL.path)
            rememberWorkspace(workspace)
        }
    }

    func setWorkspace(_ path: String) {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue else {
            setError("项目目录不存在或无法访问，未更改新任务目录。")
            return
        }
        let next = URL(fileURLWithPath: path).standardizedFileURL.path
        if let selectedHistory,
           URL(fileURLWithPath: selectedHistory.workspace).standardizedFileURL.path != next {
            self.selectedHistory = nil
            sessionMode = .new
        }
        workspace = next
        rememberWorkspace(workspace)
    }

    private func rememberWorkspace(_ path: String) {
        workspaces.removeAll { $0 == path }
        workspaces.insert(path, at: 0)
        workspaces = Array(workspaces.prefix(12))
    }

    func refreshNavigator() async {
        guard let backend else { return }
        let request = UUID()
        navigatorRequest = request
        do {
            let data = try await backend.run(["project-navigator-stdin"], stdin: agyHistoryCatalog())
            let response = try JSONDecoder().decode(HistoryListResponse.self, from: data)
            guard request == navigatorRequest else { return }
            for session in terminalSessions where session.customTitle == nil {
                if let entry = liveBookmark(session).resolve(response.sessions) ?? response.sessions.first(where: session.owns) {
                    session.setAutoTitle(entry.title)
                }
            }
            navigatorRows = response.sessions
            navigatorNotice = response.warnings?.joined(separator: " ") ?? ""
        } catch {
            if request == navigatorRequest { navigatorNotice = "项目历史读取失败，点刷新重试。" }
        }
    }

    func openNavigatorEntry(_ entry: LocalHistoryEntry) {
        if let tab = tabLayout.tabs.first(where: { $0.matches(entry) }) { selectTab(tab.id) }
        else { restoreOriginal(entry) }
    }

    func openForkForHistory(_ entry: LocalHistoryEntry) {
        guard !profiles.isEmpty else {
            setError("请先在左侧添加调用配置，再换 API 注入上下文。")
            return
        }
        forkTargetEntry = entry
    }

    func jumpToForkSource(ref: String?, sessionID: String?) {
        if let live = terminalSessions.first(where: { tab in
            (ref != nil && !ref!.isEmpty && (tab.sourceHistoryRef == ref || tab.observedReference == ref)) ||
            (sessionID != nil && !sessionID!.isEmpty && tab.threadID == sessionID)
        }) {
            selectTab(live.id)
            return
        }
        if let tab = tabLayout.tabs.first(where: { item in
            (ref != nil && !ref!.isEmpty && item.reference == ref) ||
            (sessionID != nil && !sessionID!.isEmpty && item.thread == sessionID)
        }) {
            selectTab(tab.id)
            return
        }
        if let entry = navigatorRows.first(where: { row in
            (ref != nil && !ref!.isEmpty && row.history_ref == ref) ||
            (sessionID != nil && !sessionID!.isEmpty && row.sessionID == sessionID)
        }) {
            openNavigatorEntry(entry)
            return
        }
        statusMessage = "未在当前历史列表中找到源对话，可能已归档或已删除。"
    }

    private func screenToolReady(for client: ClientKind) -> Bool {
        refreshSystemPermissionStatus()
        guard permissionsPreflightComplete else {
            Task { await prepareSystemPermissions() }
            setError("正在检查系统权限，请稍候再启动 Agent。")
            return false
        }
        guard canLaunchWithConfiguredScreenTool(for: client) else {
            isToolsPresented = true
            setError("屏幕读取暂不可用，请在工具与插件中检查屏幕录制授权和实际截图状态。")
            return false
        }
        return true
    }

    func cancelOfficialLogin() {
        guard officialAction == .login, let process = officialProcess, process.isRunning else { return }
        officialNotice = "已取消登录。"
        process.terminate()
    }

    private func runOfficialAction(_ action: OfficialCodex.Action, backend: BackendClient) async throws -> Process {
        let process = OfficialCodex.accountProcess(python: backend.pythonPath, script: backend.scriptURL.path, action: action)
        officialProcess = process
        defer { officialProcess = nil }
        try process.run()
        let deadline = Date().addingTimeInterval(action == .login ? 180 : 20)
        while process.isRunning {
            if Date() >= deadline {
                process.terminate()
                throw BackendError(message: "账号操作超时。请检查网络并重试。")
            }
            do { try await Task.sleep(for: .milliseconds(150)) }
            catch {
                if process.isRunning { process.terminate() }
                throw error
            }
        }
        return process
    }

    func manageOfficialCodex(_ action: OfficialCodex.Action) async {
        guard officialAction == nil, let backend else { return }
        guard action == .status || !officialRunning else {
            officialNotice = "请先结束使用官方账号的 Codex 会话。"
            return
        }
        officialAction = action
        officialNotice = ""
        defer {
            officialAction = nil
            if usesOfficialCodex {
                statusMessage = officialNotice.isEmpty ? officialStatus.label : officialNotice
                isStatusError = officialStatus == .unknown
            }
        }
        do {
            if action != .status {
                _ = try await runOfficialAction(action, backend: backend)
            }
            let status = try await runOfficialAction(.status, backend: backend)
            guard let output = status.standardOutput as? Pipe, status.terminationStatus == 0 else {
                throw BackendError(message: "无法检查登录状态，请确认已安装 Codex CLI。")
            }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            officialStatus = try JSONDecoder().decode(OfficialCodex.Response.self, from: data).status
            if officialStatus == .unknown {
                officialNotice = "无法确认 ChatGPT 登录，请检查 Codex CLI 版本后重试。"
            } else if action == .login && officialStatus != .signedIn && officialNotice.isEmpty {
                officialNotice = "登录未完成。请在浏览器中授权后重试。"
            } else if action == .logout && officialStatus != .signedOut {
                officialNotice = "退出未完成，请检查登录状态后重试。"
            }
        } catch {
            officialStatus = .unknown
            officialNotice = (error as? BackendError)?.message ?? "无法检查登录状态，请检查 Codex CLI。"
        }
    }

    func launchOfficialCodex(directory: String, history: LocalHistoryEntry? = nil, chat: Bool = false) {
        guard !installingApplicationUpdate, let backend, ensureAgentPermissions(), let agentPermissions,
              screenToolReady(for: .codex) else { return }
        guard officialAction == nil, officialStatus != .signedOut else {
            setError("请先在电脑上打开「官方账号」并完成 ChatGPT 登录。")
            return
        }
        if let history, !OfficialCodex.owns(history) {
            setError("请选择此账号下的 Codex 对话。")
            return
        }
        let permissions = agentPermissions.mode(for: .codex)
        let launch = OfficialCodex.launch(python: backend.pythonPath, script: backend.scriptURL.path,
                                          directory: directory, history: history, permissions: permissions)
        let session = TerminalSession(client: .codex, profile: OfficialCodex.profile, model: "ChatGPT",
                                     workspace: directory, sessionMode: history == nil ? .new : .resume,
                                     gateway: "", launchSpec: launch, sourceHistoryRef: history?.history_ref,
                                     customTitle: history?.custom_title == true ? history?.title : nil,
                                     autoTitle: history?.title, permissions: permissions.label(for: .codex),
                                     interactiveChat: chat)
        if chat && !startChat(session) { return }
        addTerminal(session, original: history)
        reasoningDefaults.set(directory, forKey: "codex.official.workspace")
        statusMessage = history == nil ? "正在使用官方账号启动 Codex。" : "正在使用官方账号恢复原会话。"
        isStatusError = false
    }

    private func startChat(_ session: TerminalSession) -> Bool {
        guard let chat = session.chat, session.client == .codex, session.sessionMode == .new, !session.isGlobal else {
            setError("请用工作台配置或官方账号新建 Codex 图形对话。")
            return false
        }
        do {
            try chat.start(process: session.launchSpec.chatProcess()) { [weak self, id = session.id] code in
                self?.processDidExit(sessionID: id, exitCode: code)
            }
            return true
        } catch {
            setError("无法启动图形对话，请检查后端和项目目录。")
            return false
        }
    }

    func copyResumeCommand(session: TerminalSession? = nil, history: LocalHistoryEntry? = nil) async throws -> Bool {
        guard let backend else { throw BackendError(message: "本机后端尚未就绪。") }
        let entry: LocalHistoryEntry
        var pid: Int32?
        if let session {
            let thread = session.chat?.snapshot.thread_id ?? activity(session).transcript?.id
            guard let thread, !thread.isEmpty else { throw BackendError(message: "请先发送一条消息，等待工作台识别原会话。") }
            let action = session.isGlobal ? "history-list-global" : "history-list"
            let matches = try await readDesktopHistory([action, "--workspace", session.workspace, "--include-archived"], client: .codex)
                .filter { $0.sessionID == thread && $0.isGlobal == session.isGlobal && $0.profile_id == session.profileID }
            guard selectedTerminal === session, matches.count == 1, let match = matches.first,
                  thread == (session.chat?.snapshot.thread_id ?? activity(session).transcript?.id)
            else { throw BackendError(message: "未找到唯一的原会话记录，或当前标签已切换。请稍后重试。") }
            entry = match
            if activity(session).watch?.target.live == true { pid = TranscriptRequest(session)?.pid }
        } else if let history {
            entry = history
        } else { throw BackendError(message: "未选择会话。") }
        let command = try CodexResumeCommand.make(python: backend.pythonPath, script: backend.scriptURL.path,
                                                   entry: entry, terminalPID: pid)
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(command, forType: .string) else {
            throw BackendError(message: "无法写入剪贴板，请重试。")
        }
        return pid != nil
    }

    func transferToTerminal(_ session: TerminalSession, turn: String) async throws {
        guard selectedTerminal === session, let chat = session.chat, let backend,
              !installingApplicationUpdate, let mode = agentPermissions?.mode(for: .codex),
              checkingTerminal.insert(session.id).inserted else { throw BackendError(message: "当前会话暂时无法切换。") }
        defer { checkingTerminal.remove(session.id) }
        let rows = try await readDesktopHistory(["history-list", "--workspace", session.workspace], client: .codex)
        let matches = rows.filter(session.owns)
        guard matches.count == 1, let history = matches.first else {
            throw BackendError(message: "尚未找到唯一的原会话记录。请稍后重试，或在历史中检查是否已归档。")
        }
        let terminal = try session.resumedTerminal(history: history, turn: turn, mode: mode)
        let arguments = Array(terminal.launchSpec.arguments.dropFirst(2))
        _ = try await backend.run(arguments + ["--check-resume"])
        // The user may have sent another message or switched tabs during either read.
        guard selectedTerminal === session, !installingApplicationUpdate, !Task.isCancelled,
              session.isRunning, chat.terminalBlocker == nil, chat.snapshot.finished_turn_id == turn,
              agentPermissions?.mode(for: .codex) == mode, session.owns(history),
              !terminalSessions.contains(where: { $0 !== session && ($0.owns(history) ||
                  ($0.isRunning && activity($0).transcript?.id == history.sessionID)) }) else {
            throw BackendError(message: "当前对话或输入状态已变化，未切换终端。")
        }
        // Only processDidExit can install the replacement, after the helper reaps its child.
        terminalHandoffs[session.id] = terminal
        chat.close()
    }

    func requestLaunch(chat: Bool = false) {
        guard !installingApplicationUpdate else { return }
        guard !chat || (supportsChat && canLaunch) else { return }
        if usesSystemCLI {
            launchGlobal(client: activeClient)
            return
        }
        guard screenToolReady(for: activeClient) else { return }
        guard ensureAgentPermissions() else { return }
        if sessionMode == .continue {
            restoreRecentInProject()
            return
        }
        if launchScope == .official {
            guard usesOfficialCodex else { return }
            launchOfficialCodex(directory: workspace, chat: chat)
            return
        }
        guard !selectedProfileID.isEmpty, !selectedModel.isEmpty, !workspace.isEmpty else {
            setError("请选择调用 Key、模型和工作目录。")
            return
        }
        pendingSessionMode = sessionMode
        if sessionMode == .resume {
            guard selectedHistory != nil else {
                Task { await showHistory() }
                return
            }
            isRestoreConfirmationPresented = true
            return
        }
        launchConfirmed(chat: chat)
    }

    func selectSessionMode(_ mode: SessionMode) {
        switch mode {
        case .new:
            selectedHistory = nil
            sessionMode = .new
        case .continue:
            restoreRecentInProject()
        case .resume:
            Task { await showHistory() }
        }
    }

    private func restoreRecentInProject() {
        guard backend != nil, !installingApplicationUpdate, !isFindingRecentSession else { return }
        guard !workspace.isEmpty else { setError("请先选择项目目录。"); return }
        let directory = workspace
        let client = activeClient
        let scope = launchScope
        isFindingRecentSession = true
        Task {
            defer { isFindingRecentSession = false }
            do {
                let rows = try await readDesktopHistory(["history-list-global", "--workspace", directory], client: client)
                guard workspace == directory, activeClient == client, launchScope == scope else { return }
                guard let entry = OfficialCodex.recent(in: rows, officialOnly: scope == .official) else {
                    let label = scope == .official ? OfficialCodex.profile.name : client.title
                    setError(historyWarning.isEmpty ? "当前项目暂无 \(label) 对话可恢复。" : historyWarning)
                    return
                }
                restoreOriginal(entry)
            } catch { setError(error.localizedDescription) }
        }
    }

    private func agyHistoryCatalog() throws -> Data {
        let candidates = Dictionary(uniqueKeysWithValues: profiles.map { profile in
            let entry = modelCatalog.entry(profile: profile.id, gateway: profile.gateway ?? defaultGateway,
                                           catalogURL: profile.model_catalog_url ?? "")
            return (profile.id, Array(Set(entry.models + [entry.selected]).subtracting([""])))
        })
        return try JSONEncoder().encode(candidates)
    }

    private func readDesktopHistory(_ args: [String], client: ClientKind? = nil) async throws -> [LocalHistoryEntry] {
        guard let backend else { throw BackendError(message: "本机后端尚未就绪。") }
        var options = args
        if let client { options += ["--client", client.rawValue] }
        var input: Data?
        if client == nil || client == .agy {
            input = try agyHistoryCatalog()
            options.append("--include-agy")
        }
        let result = try JSONDecoder().decode(HistoryListResponse.self, from: await backend.run(options, stdin: input))
        historyWarning = result.warnings?.joined(separator: " ") ?? ""
        return result.sessions
    }

    func showHistory(restore: Bool = false) async {
        guard backend != nil else { return }
        guard !isLoadingHistory else { return }
        guard !workspace.isEmpty else { setError("请先选择项目目录。"); return }
        historyScope = restore ? "restoreWorkspace" : "workspace"
        isHistoryPresented = true
        isLoadingHistory = true
        historyError = ""
        do {
            let rows = try await readDesktopHistory(["history-list-global", "--workspace", workspace, "--include-archived"], client: activeClient)
            historySessions = usesOfficialCodex ? rows.filter(OfficialCodex.owns) : rows
            await loadHistoryProjects()
        } catch {
            historyError = error.localizedDescription
        }
        isLoadingHistory = false
    }

    func showGlobalHistory() async {
        guard backend != nil else { return }
        guard !isLoadingHistory else { return }
        historyScope = "global"
        isHistoryPresented = true
        isLoadingHistory = true
        historyError = ""
        do {
            historySessions = try await readDesktopHistory(["history-list-global", "--include-archived"])
            await loadHistoryProjects()
        } catch {
            historyError = error.localizedDescription
        }
        isLoadingHistory = false
    }

    func loadHistoryProjects() async {
        guard let backend else { return }
        do {
            let data = try await backend.run(["history-projects", "--include-archived"])
            historyProjects = try JSONDecoder().decode(HistoryProjectsResponse.self, from: data).projects
        } catch { historyProjects = [] }
    }

    private var pendingTerminalNames: [UUID: Task<Void, Never>] = [:]

    private func openHistoryReferences(_ session: TerminalSession) async throws -> [String] {
        guard let backend, let pid = session.control.existingView?.process.shellPid, pid > 1 else { return [] }
        let data = try await backend.run(["terminal-history-refs", "--terminal-pid", String(pid), "--client", session.client.rawValue])
        return try JSONDecoder().decode([String].self, from: data)
    }

    private func syncNameWhenHistoryAppears(_ session: TerminalSession, title: String) {
        pendingTerminalNames[session.id] = Task { [weak self, weak session] in
            var delay = 3
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, let session, session.isRunning,
                      session.customTitle == title, session.namedHistoryRef == nil else { return }
                delay = min(60, delay * 2)
                do {
                    let refs = try await openHistoryReferences(session)
                    guard !Task.isCancelled, !refs.isEmpty || session.chat != nil else { continue }
                    let result = try await terminalRenameChoices(session, openRefs: refs)
                    guard !Task.isCancelled, let ref = result.matched else { continue }
                    pendingTerminalNames[session.id] = nil
                    try await renameTerminal(session, title: title, reference: ref)
                    return
                } catch {
                    if !Task.isCancelled { setError("标签已命名，历史同步失败：\(error.localizedDescription)") }
                    return
                }
            }
        }
    }

    func terminalRenameChoices(_ session: TerminalSession, openRefs: [String]? = nil) async throws -> (rows: [LocalHistoryEntry], matched: String?) {
        let rows = try await readDesktopHistory(["history-list-global", "--workspace", session.workspace, "--include-archived"], client: session.client)
        let claimed = Set(terminalSessions.filter { $0.id != session.id && $0.isRunning }.compactMap(\.namedHistoryRef))
        let candidates = rows.filter {
            $0.isGlobal == session.isGlobal && (session.isGlobal || $0.profile_id == session.profileID)
                && $0.history_ref != session.forkSourceRef && !claimed.contains($0.history_ref)
        }
        if session.chat != nil {
            let matches = candidates.filter(session.owns)
            return (matches, matches.count == 1 ? matches[0].history_ref : nil)
        }
        let refs: [String]
        if let openRefs { refs = openRefs } else { refs = try await openHistoryReferences(session) }
        let matches = candidates.filter { refs.contains($0.history_ref) }
        let recent = candidates.filter { $0.updated_at >= Int(session.openedAt.timeIntervalSince1970) || refs.contains($0.history_ref) }
        return (recent, matches.count == 1 ? matches[0].history_ref : nil)
    }

    private func saveHistoryTitle(reference: String, title: String) async throws {
        guard let backend else { throw BackendError(message: "本机后端尚未就绪。") }
        let payload = try JSONSerialization.data(withJSONObject: ["history_ref": reference, "title": title])
        _ = try await backend.run(["history-rename-stdin"], stdin: payload)
        historySessions = historySessions.map { row in
            guard row.history_ref == reference else { return row }
            var updated = row
            updated.title = title
            updated.custom_title = true
            return updated
        }
        for session in terminalSessions where session.namedHistoryRef == reference {
            session.setTitle(title, reference: reference)
        }
        checkpointTabs()
    }

    func renameTerminal(_ session: TerminalSession, title: String, reference: String?) async throws {
        guard terminalSessions.contains(where: { $0.id == session.id }) else { throw BackendError(message: "该标签已关闭。") }
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.unicodeScalars.count <= 180 else { throw BackendError(message: "请填写 1 至 180 个字符。") }
        pendingTerminalNames.removeValue(forKey: session.id)?.cancel()
        let target = session.namedHistoryRef ?? reference
        if let target {
            guard target != session.forkSourceRef else { throw BackendError(message: "请选择分支自己的对话记录。") }
            try await saveHistoryTitle(reference: target, title: clean)
        }
        session.setTitle(clean, reference: target)
        checkpointTabs()
        if target == nil && session.isRunning { syncNameWhenHistoryAppears(session, title: clean) }
        statusMessage = target == nil ? "标签已命名，等待关联历史记录。" : "标签和历史会话名称已更新。"
        isStatusError = false
    }

    func renameHistory(_ entry: LocalHistoryEntry, title: String) async {
        do {
            try await saveHistoryTitle(reference: entry.history_ref, title: title.trimmingCharacters(in: .whitespacesAndNewlines))
            statusMessage = "会话名称已保存。"; isStatusError = false
        } catch { setError("保存会话名称失败：\(error.localizedDescription)") }
    }

    func assignHistoryProject(_ entry: LocalHistoryEntry, projectID: String?) async {
        do {
            let payload = try JSONSerialization.data(withJSONObject: ["history_ref": entry.history_ref, "project_id": projectID as Any])
            _ = try await backend?.run(["history-project-assign-stdin"], stdin: payload)
            await showHistoryData()
        } catch { setError("调整项目归属失败：\(error.localizedDescription)") }
    }

    private func showHistoryData() async {
        guard backend != nil else { return }
        do {
            var args = ["history-list-global", "--include-archived"]
            if historyScope != "global" { args += ["--workspace", workspace] }
            let rows = try await readDesktopHistory(args, client: historyScope == "global" ? nil : activeClient)
            historySessions = historyScope != "global" && usesOfficialCodex ? rows.filter(OfficialCodex.owns) : rows
            await loadHistoryProjects()
        } catch { historyError = error.localizedDescription }
    }

    func setHistoryProjectArchived(_ project: HistoryProject, archived: Bool) async {
        guard let backend else { return }
        do {
            let payload = try JSONSerialization.data(withJSONObject: ["project_id": project.id, "archived": archived])
            _ = try await backend.run(["history-project-archive-stdin"], stdin: payload)
            await loadHistoryProjects()
        } catch { setError("调整项目归档失败：\(error.localizedDescription)") }
    }

    func deleteHistoryProject(_ project: HistoryProject) async {
        guard let backend else { return }
        do {
            let payload = try JSONSerialization.data(withJSONObject: ["project_id": project.id])
            _ = try await backend.run(["history-project-delete-stdin"], stdin: payload)
            await showHistoryData()
        } catch { setError("删除项目分类失败：\(error.localizedDescription)") }
    }

    func createHistoryProject(name: String, parentID: String?) async {
        do {
            let payload = try JSONSerialization.data(withJSONObject: ["name": name, "parent_id": parentID as Any])
            _ = try await backend?.run(["history-project-create-stdin"], stdin: payload)
            await loadHistoryProjects()
        } catch { setError("创建项目失败：\(error.localizedDescription)") }
    }

    private func updateHistoryArchive(reference: String, sessionID: String, client: String, archived: Bool) async throws {
        guard let backend else { throw RemoteWorkbenchError.invalid("本机后端尚未就绪") }
        let payload = try JSONSerialization.data(withJSONObject: ["history_ref": reference, "history_id": sessionID,
                                                                 "client": client, "archived": archived])
        _ = try await backend.run(["history-archive-stdin"], stdin: payload)
        historySessions = historySessions.map { entry in
            guard entry.history_ref == reference else { return entry }
            var updated = entry; updated.archived = archived; return updated
        }
    }

    func archiveHistory(_ entry: LocalHistoryEntry, archived: Bool) async {
        guard archivingHistoryRef.isEmpty else { return }
        archivingHistoryRef = entry.history_ref
        defer { archivingHistoryRef = "" }
        do {
            try await updateHistoryArchive(reference: entry.history_ref, sessionID: entry.sessionID, client: entry.client, archived: archived)
            statusMessage = archived ? "已归档；可在「已归档」中查找和取消归档。" : "已取消归档。"
            isStatusError = false
        } catch { setError(error.localizedDescription) }
    }

    func chooseHistory(_ entry: LocalHistoryEntry) {
        guard historyScope == "workspace" else {
            if let tab = pickingTab {
                guard entry.client == tab.client.rawValue, entry.profile_id == tab.profileID, entry.isGlobal == tab.isGlobal,
                      historySessions.contains(entry), !entry.isArchived else { return }
                checkpointTabs { layout in
                    guard let index = layout.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
                    layout.tabs[index].reference = entry.history_ref
                    layout.tabs[index].thread = entry.sessionID
                }
                isHistoryPresented = false
                selectTab(tab.id)
                return
            }
            restoreOriginal(entry)
            isHistoryPresented = false
            return
        }
        activeClient = entry.clientKind
        selectedHistory = entry
        sessionMode = .resume
        isHistoryPresented = false
    }

    private func restoreOriginal(_ entry: LocalHistoryEntry, reasoningEffort: String? = nil) {
        guard !installingApplicationUpdate else { return }
        refreshSystemPermissionStatus()
        var isDirectory: ObjCBool = false
        guard !entry.workspace.isEmpty, FileManager.default.fileExists(atPath: entry.workspace, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            setError("原项目目录不存在或无法访问。")
            return
        }
        if let existing = terminalSessions.first(where: { $0.owns(entry) }) {
            selectTerminal(existing.id)
            return
        }
        if entry.clientKind == .agy {
            guard entry.agy_idle == true else { setError("该 Antigravity 会话仍在运行，请先检查原终端。"); return }
            if entry.isGlobal {
                launchGlobal(client: .agy, history: entry)
            } else {
                launchPrivateAgy(entry, requestedEffort: reasoningEffort)
            }
            return
        }
        if entry.isGlobal {
            launchGlobal(client: entry.clientKind, history: entry)
            return
        }
        guard screenToolReady(for: entry.clientKind) else { return }
        guard ensureAgentPermissions() else { return }
        if OfficialCodex.owns(entry) {
            launchOfficialCodex(directory: entry.workspace, history: entry)
            return
        }
        let originalProfile = profileOrRoute(id: entry.profile_id)
        guard let originalProfile else {
            setError("原调用配置已移除或无法识别。可在原项目从历史创建分支。")
            return
        }
        launchWorkbench(client: entry.clientKind, profile: originalProfile,
                        model: entry.configured_model ?? entry.model, directory: entry.workspace,
                        targetGateway: entry.gateway, mode: .resume, history: entry, original: true, effort: reasoningEffort)
    }

    func loadModelsForFork(profileID: String) async throws -> [String] {
        guard let profile = profiles.first(where: { $0.id == profileID }) else {
            throw BackendError(message: "找不到目标调用配置。")
        }
        let targetGateway = profile.gateway ?? defaultGateway
        let catalogURL = profile.model_catalog_url ?? ""
        if let modelLoader {
            let response = try await modelLoader(profileID)
            let fetched = Array(Set(response.models.filter { !$0.isEmpty })).sorted()
            return fetched.isEmpty ? modelCatalog.entry(profile: profileID, gateway: targetGateway, catalogURL: catalogURL).models : fetched
        }
        guard let backend else { throw BackendError(message: "本机后端尚未就绪。") }
        let data = try await backend.run(["profile-models", "--profile-id", profileID])
        let response = try JSONDecoder().decode(ModelResponse.self, from: data)
        let fetched = Array(Set(response.models.filter { !$0.isEmpty })).sorted()
        let cached = modelCatalog.entry(profile: profileID, gateway: targetGateway, catalogURL: catalogURL)
        let merged = fetched.isEmpty ? cached.models : fetched
        if !fetched.isEmpty {
            modelCatalog.remember(profile: profileID, gateway: targetGateway, catalogURL: catalogURL,
                                  selected: cached.selected, models: fetched, effortLevels: response.effort_levels ?? [:])
        }
        return merged
    }

    func openForkForSession(_ session: TerminalSession) async {
        guard !isResolvingFork, session.sshHost == nil else { return }
        guard !profiles.isEmpty else {
            setError("请先在左侧添加至少一个调用配置，再换 API 注入上下文。")
            return
        }
        isResolvingFork = true
        defer { isResolvingFork = false }
        let tab = liveBookmark(session)
        guard tab.hasIdentity else {
            statusMessage = "当前会话尚未保存唯一历史记录，请先完成一轮对话后再换 API 注入上下文。"
            isStatusError = false
            return
        }
        do {
            let rows = try await readDesktopHistory(["history-list-global", "--workspace", session.workspace], client: session.client)
            guard let entry = tab.resolve(rows) else {
                statusMessage = "未能唯一确认当前会话的历史记录，请先完成一轮对话后重试。"
                isStatusError = false
                return
            }
            forkTargetEntry = entry
        } catch {
            setError(error.localizedDescription)
        }
    }

    func launchFork(from entry: LocalHistoryEntry, profile: KeyProfile, model targetModel: String, agyProtocol requestedProtocol: String? = nil) {
        guard !installingApplicationUpdate else { return }
        let cleanModel = targetModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanModel.isEmpty else { setError("请选择或输入目标模型。"); return }
        guard screenToolReady(for: entry.clientKind), ensureAgentPermissions() else { return }
        let targetGateway = profile.gateway ?? defaultGateway
        if entry.clientKind == .agy {
            launchPrivateAgy(forkFrom: entry, targetProfile: profile, targetModel: cleanModel,
                             targetDirectory: entry.workspace, requestedProtocol: requestedProtocol)
        } else {
            launchWorkbench(client: entry.clientKind, profile: profile, model: cleanModel,
                            directory: entry.workspace, targetGateway: targetGateway,
                            mode: .resume, history: entry, original: false)
        }
    }

    func launchConfirmed(chat: Bool = false) {
        guard !installingApplicationUpdate, let selectedProfile else { return }
        let mode = pendingSessionMode
        let history = mode == .resume ? selectedHistory : nil
        guard mode != .resume || history != nil else { return }
        guard ensureAgentPermissions(), history == nil || history?.clientKind == activeClient else { return }
        launchWorkbench(client: activeClient, profile: selectedProfile, model: selectedModel, directory: workspace,
                        targetGateway: gateway, mode: mode, history: history, chat: chat)
        pendingSessionMode = .new
        selectedHistory = nil
        sessionMode = .new
    }

    private func launchWorkbench(client: ClientKind, profile: KeyProfile, model: String, directory: String,
                                 targetGateway: String, mode: SessionMode, history: LocalHistoryEntry?,
                                 original: Bool = false, effort: String? = nil, chat: Bool = false) {
        if profile.id.hasPrefix("route-"), !routeProxy.isRunning {
            Task {
                do {
                    try await ensureRouteProxyRunning()
                    launchWorkbench(client: client, profile: profile, model: model, directory: directory,
                                    targetGateway: targetGateway, mode: mode, history: history,
                                    original: original, effort: effort, chat: chat)
                } catch {
                    setError(error.localizedDescription)
                }
            }
            return
        }
        if client == .agy {
            launchPrivateAgy(original ? history : nil, forkFrom: original ? nil : history, targetProfile: profile,
                             targetModel: model, targetDirectory: directory, requestedEffort: effort)
            return
        }
        guard let backend, let agentPermissions else { return }
        let action: String
        if original { action = "history-resume-original" }
        else if let history { action = history.isGlobal ? "history-import-launch" : "history-launch" }
        else { action = client == .codex ? "codex-launch" : "launch" }
        let shellPath = ProcessInfo.processInfo.environment["SHELL"].flatMap {
            FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil
        } ?? "/bin/zsh"
        let permissions = agentPermissions.mode(for: client)
        var backendArguments = [backend.scriptURL.path, action, "--workspace", directory,
                                "--permission-mode", permissions.rawValue]
        let options = effortOptions(client, profile, targetGateway, model)
        let requestedEffort = options.effective(effort ?? reasoningEffort(client: client, profile: profile.id, model: model, gateway: targetGateway))
        if requestedEffort != "default" { backendArguments += ["--reasoning-effort", requestedEffort] }
        if !original {
            backendArguments += ["--profile-id", profile.id, "--model", model,
                                 "--session-mode", mode.rawValue, "--gateway-url", targetGateway]
        }
        if let history {
            backendArguments += ["--history-ref", history.history_ref,
                                 "--session-id", history.sessionID, "--client", history.client]
            if !original { backendArguments.append("--fork-history") }
        }
        let thread = client == .claude && mode == .new ? UUID().uuidString.lowercased() : nil
        if let thread { backendArguments += ["--session-id", thread] }
        let backendCommand = ([backend.pythonPath] + backendArguments).map(shellQuote).joined(separator: " ")
        let inheritedPath = ProcessInfo.processInfo.environment["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let terminalPath = "\(NSHomeDirectory())/.local/bin:\(inheritedPath)"
        let backendStatus = "backend_status=$?; if [ \"$backend_status\" -ne 0 ]; then exit \"$backend_status\"; fi"
        let launch = TerminalLaunchSpec(
            executable: chat ? backend.pythonPath : shellPath,
            arguments: chat ? backendArguments : ["-l", "-i", "-c", "trap ':' INT; printf '%s\\n' \(shellQuote("权限：" + permissions.label(for: client))); \(backendCommand); \(backendStatus); exec \(shellQuote(shellPath)) -l -i"],
            workspace: directory,
            environment: [
                "HOME=\(NSHomeDirectory())",
                "PATH=\(terminalPath)",
                "SHELL=\(shellPath)",
                "TERM=xterm-256color",
                "COLORTERM=truecolor",
                "LANG=en_US.UTF-8",
            ] + agentNetworkEnvironment(ProcessInfo.processInfo.environment)
        )
        let session = TerminalSession(client: client, profile: profile, model: model,
                                      workspace: directory, sessionMode: mode, gateway: targetGateway,
                                      launchSpec: launch, sourceHistoryRef: original ? history?.history_ref : nil,
                                      forkSourceRef: original ? history?.fork_source_ref : history?.history_ref,
                                      forkSourceID: original ? history?.fork_source_id : history?.sessionID,
                                      forkSourceTitle: original ? history?.fork_source_title : history?.title,
                                      forkSourceProfile: original ? history?.fork_source_profile : history?.profile_name,
                                      customTitle: original && history?.custom_title == true ? history?.title : nil,
                                      autoTitle: original ? history?.title : nil,
                                      permissions: permissions.label(for: client), interactiveChat: chat, effortOptions: options)
        if chat && !startChat(session) { return }
        session.threadID = thread
        addTerminal(session, original: original ? history : nil)
        if let history {
            statusMessage = original ? "正在用原配置恢复「\(history.title)」。" : "正在从「\(history.title)」创建分支。"
        } else {
            statusMessage = chat ? "已创建 \(client.title) 图形对话。" : "已创建独立的 \(client.title) 终端会话。"
        }
        isStatusError = false
    }

    private func launchPrivateAgy(_ entry: LocalHistoryEntry? = nil, forkFrom sourceEntry: LocalHistoryEntry? = nil,
                                  targetProfile: KeyProfile? = nil, targetModel: String? = nil,
                                  targetDirectory: String? = nil, requestedEffort: String? = nil,
                                  requestedProtocol: String? = nil) {
        guard !installingApplicationUpdate else { return }
        guard screenToolReady(for: .agy) else { return }
        guard ensureAgentPermissions(), let permissions = agentPermissions?.mode(for: .agy) else { return }
        let profile = entry.map { row in profiles.first { $0.id == row.profile_id } } ?? targetProfile ?? selectedProfile
        let model = entry?.model ?? targetModel ?? selectedModel
        let directory = entry?.workspace ?? targetDirectory ?? workspace
        let targetGateway = entry?.gateway ?? targetProfile?.gateway ?? defaultGateway
        guard let backend, let profile, !model.isEmpty, !directory.isEmpty else {
            setError(entry == nil ? "请选择调用 Key、模型和工作目录。" : "无法确认这条历史的原调用配置。请选回原配置、模型和目录后启动一次，再恢复。")
            return
        }
        guard AntigravityCLI.executable != nil else { setError("请到「更新与客户端」安装 Antigravity。"); return }
        let protocolName = entry?.agy_protocol ?? requestedProtocol ?? agyProtocols[profile.id] ?? "openai"
        guard ["openai", "genai"].contains(protocolName) else { setError("无法确认原网关协议。"); return }
        var args = [backend.scriptURL.path, "agy-launch", "--profile-id", profile.id, "--model", model,
                    "--workspace", directory, "--agy-protocol", protocolName, "--gateway-url", targetGateway,
                    "--agy-permission", permissions.rawValue]
        if let entry { args += ["--session-id", entry.sessionID] }
        if let sourceEntry {
            args += ["--fork-history", "--history-ref", sourceEntry.history_ref, "--session-id", sourceEntry.sessionID]
        }
        let effort = effortOptions(.agy, profile, targetGateway, model).effective(requestedEffort ?? reasoningEffort(client: .agy, profile: profile.id, model: model, gateway: targetGateway, protocolName: protocolName))
        if effort != "default" { args += ["--reasoning-effort", effort] }
        let source = ProcessInfo.processInfo.environment
        let environment = ["HOME=\(NSHomeDirectory())", "PATH=\(source["PATH"] ?? "/usr/bin:/bin")",
                           "SHELL=\(source["SHELL"] ?? "/bin/zsh")", "LANG=en_US.UTF-8",
                           "TERM=xterm-256color", "COLORTERM=truecolor"] + agentNetworkEnvironment(source)
        let launch = TerminalLaunchSpec(executable: backend.pythonPath, arguments: args, workspace: directory,
                                        environment: environment)
        let session = TerminalSession(client: .agy, profile: profile, model: model, workspace: directory,
                                      sessionMode: entry == nil && sourceEntry == nil ? .new : .resume, gateway: targetGateway, launchSpec: launch,
                                      sourceHistoryRef: entry?.history_ref,
                                      forkSourceRef: sourceEntry?.history_ref ?? entry?.fork_source_ref,
                                      forkSourceID: sourceEntry?.sessionID ?? entry?.fork_source_id,
                                      forkSourceTitle: sourceEntry?.title ?? entry?.fork_source_title,
                                      forkSourceProfile: sourceEntry?.profile_name ?? entry?.fork_source_profile,
                                      customTitle: entry?.custom_title == true ? entry?.title : nil,
                                      autoTitle: entry?.title, permissions: permissions.label(for: .agy),
                                      effortOptions: effortOptions(.agy, profile, targetGateway, model))
        addTerminal(session, original: entry)
        statusMessage = "正在使用「\(profile.name)」启动 Antigravity。"
        isStatusError = false
    }

    func showSSHSetup(_ tab: WorkspaceTab? = nil) {
        sshBookmarkID = tab?.id
        sshAlias = tab?.sshHost ?? reasoningDefaults.string(forKey: "ssh.lastHost") ?? ""
        sshProject = tab?.workspace ?? reasoningDefaults.string(forKey: "ssh.lastProject") ?? "~"
        sshClient = tab?.client ?? activeClient
        sshSetupPresented = true
    }

    func launchSSH() {
        guard !installingApplicationUpdate, let spec = SSHHost.launch(sshAlias, project: sshProject, client: sshClient) else { return }
        let profile = KeyProfile(id: "ssh:\(sshAlias)", name: "SSH · \(sshAlias)", gateway: nil)
        let session = TerminalSession(client: sshClient, profile: profile, model: "远端配置", workspace: sshProject,
                                      sessionMode: .new, gateway: "", launchSpec: spec,
                                      permissions: "远端系统 CLI", sshHost: sshAlias)
        reasoningDefaults.set(sshAlias, forKey: "ssh.lastHost")
        reasoningDefaults.set(sshProject, forKey: "ssh.lastProject")
        addTerminal(session, replacing: sshBookmarkID)
        sshSetupPresented = false
        statusMessage = "正在连接 \(sshAlias)，请在终端核对主机身份。"
        isStatusError = false
    }

    func launchGlobal(client: ClientKind, history: LocalHistoryEntry? = nil, directory: String? = nil) {
        guard !installingApplicationUpdate else { return }
        let directory = history?.workspace ?? directory ?? workspace
        var isDirectory: ObjCBool = false
        guard !directory.isEmpty, FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            setError("请选择一个存在的项目目录后再启动系统 CLI。")
            return
        }
        let shellPath = ProcessInfo.processInfo.environment["SHELL"].flatMap {
            FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil
        } ?? "/bin/zsh"
        var command = [client.rawValue]
        let thread = client == .claude && history == nil ? UUID().uuidString.lowercased() : nil
        if let thread { command += ["--session-id", thread] }
        if client == .agy {
            guard let executable = AntigravityCLI.systemExecutable else { setError("系统 CLI 模式需要系统安装的 agy，请改用工作台配置或安装系统版。"); return }
            command = [executable]
            if let history {
                guard UUID(uuidString: history.sessionID) != nil else { setError("agy 会话 ID 无效。"); return }
                command += ["--conversation", history.sessionID]
            }
        } else if let history {
            guard UUID(uuidString: history.sessionID) != nil else { setError("历史会话标识无效。"); return }
            command += [client == .codex ? "resume" : "--resume", history.sessionID]
        }
        let invocation = command.map(shellQuote).joined(separator: " ")
        let shellCommand = client == .agy
            ? "cd \(shellQuote(directory)) && exec \(invocation)"
            : "cd \(shellQuote(directory)) && \(invocation); exec \(shellQuote(shellPath)) -l -i"
        var inherited = ProcessInfo.processInfo.environment
        // These describe our actual PTY, regardless of how Finder or another
        // terminal launched the app. Keep CLI homes, credentials and proxies.
        inherited["TERM"] = "xterm-256color"
        inherited["COLORTERM"] = "truecolor"
        let launch = TerminalLaunchSpec(
            executable: shellPath,
            arguments: ["-l", "-i", "-c", shellCommand],
            workspace: directory,
            environment: inherited.map { "\($0.key)=\($0.value)" }
        )
        let session = TerminalSession(client: client, profile: nil, model: "系统配置",
                                      workspace: directory, sessionMode: history == nil ? .new : .resume,
                                      gateway: "系统环境", launchSpec: launch, isGlobal: true,
                                      sourceHistoryRef: history?.history_ref,
                                      customTitle: history?.custom_title == true ? history?.title : nil,
                                      autoTitle: history?.title)
        session.threadID = thread
        addTerminal(session, original: history)
        statusMessage = history.map { "正在用系统 CLI 恢复「\($0.title)」。" } ?? "已用系统配置启动 \(client.title)。"
        isStatusError = false
    }

    func processDidExit(sessionID: UUID, exitCode: Int32?) {
        guard let session = terminalSessions.first(where: { $0.id == sessionID }) else { return }
        pendingTerminalNames.removeValue(forKey: sessionID)?.cancel()
        session.processDidExit(exitCode)
        if let terminal = terminalHandoffs.removeValue(forKey: sessionID) {
            guard exitCode == 0, !installingApplicationUpdate else {
                setError("未确认图形进程正常退出，未启动新终端。可从历史记录恢复原会话。")
                return
            }
            let selected = selectedTerminalID == sessionID
            session.control.setSelected(false)
            activities[sessionID] = nil
            terminal.threadID = session.threadID ?? session.chat?.snapshot.thread_id
            addTerminal(terminal, replacing: session.id, select: selected)
            statusMessage = "正在用原会话打开终端。点「对话」可切回图形视图。"
            isStatusError = false
            return
        }
        activities[sessionID]?.remote = false
        checkpointTabs()
        Task { await refreshUsage() }
        if let exitCode, exitCode != 0 {
            setError("\(session.client.title) 已退出，状态码 \(exitCode)。")
        } else {
            statusMessage = "\(session.client.title) 会话已结束。"
            isStatusError = false
        }
    }

    func closeSession(_ session: TerminalSession) {
        pendingTerminalNames.removeValue(forKey: session.id)?.cancel()
        if session.isRunning { session.stop() }
        if selectedTerminalID == session.id {
            selectTerminal(terminalSessions.last(where: { $0.id != session.id })?.id, checkpoint: false)
        }
        terminalSessions.removeAll { $0.id == session.id }
        activities[session.id] = nil
        conversationTabs.remove(session.id)
        interactiveTabs.remove(session.id)
        terminalHandoffs[session.id] = nil
        checkpointTabs { $0.tabs.removeAll { $0.id == session.id } }
        scheduledRefresh?.cancel()
        scheduledRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            await self?.refreshNavigator()
        }
    }

    private func setError(_ message: String) {
        statusMessage = message
        isStatusError = true
    }
}

