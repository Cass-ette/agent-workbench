import Foundation

enum RouteProtocol: String, CaseIterable, Codable, Identifiable {
    case anthropic
    case openaiResponses = "openai_responses"
    case openaiChat = "openai_chat"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .anthropic: "Claude Messages"
        case .openaiResponses: "Codex Responses"
        case .openaiChat: "Chat Completions"
        }
    }

    var shortLabel: String {
        switch self {
        case .anthropic: "Claude"
        case .openaiResponses: "Codex"
        case .openaiChat: "Chat"
        }
    }

    var matchingClient: ClientKind {
        switch self {
        case .anthropic: .claude
        case .openaiResponses: .codex
        case .openaiChat: .agy
        }
    }
}

struct RouteFallbackPolicy: Codable, Equatable, Hashable {
    var on_status: [Int] = [401, 402, 403, 429, 500, 502, 503, 504, 529]
    var on_timeout: Bool = true
    var on_network: Bool = true
    var cooldown_402_sec: Int = 1800
    var cooldown_429_sec: Int = 60
    var cooldown_5xx_sec: Int = 30
}

struct RouteNode: Codable, Identifiable, Equatable, Hashable {
    var id: String
    var profile_id: String
    var allowed_models: [String] = []
    var model_map: [String: String] = [:]
    var timeout_sec: Int = 20
    var enabled: Bool = true
    var guardrail: String = "none" // "none" | "confirm"
    var fallback: RouteFallbackPolicy = RouteFallbackPolicy()
}

struct RouteRule: Codable, Identifiable, Equatable, Hashable {
    var id: String
    var label: String
    var match_pattern: String = "*"
    var nodes: [RouteNode] = []
}

struct RouteConfig: Codable, Identifiable, Equatable, Hashable {
    var id: String
    var name: String
    var protocolName: String
    var sticky: Bool = true
    var recover_mode: String = "cooldown"
    var default_model: String = ""
    var rules: [RouteRule] = []

    enum CodingKeys: String, CodingKey {
        case id, name, sticky, recover_mode, default_model, rules
        case protocolName = "protocol"
    }

    var routeProtocol: RouteProtocol {
        get { RouteProtocol(rawValue: protocolName) ?? .anthropic }
        set { protocolName = newValue.rawValue }
    }

    var totalNodeCount: Int {
        rules.reduce(0) { $0 + $1.nodes.count }
    }

    var asVirtualProfile: KeyProfile {
        KeyProfile(id: id, name: name, gateway: "route://\(id)", model_catalog_url: "")
    }

    static func draft(protocol proto: RouteProtocol = .anthropic, profiles: [KeyProfile] = []) -> RouteConfig {
        let initialNodes: [RouteNode] = profiles.prefix(2).map { profile in
            RouteNode(id: "node-\(UUID().uuidString.prefix(8).lowercased())", profile_id: profile.id)
        }
        return RouteConfig(
            id: "",
            name: proto == .anthropic ? "Claude 主备自动回退" : proto == .openaiResponses ? "Codex 主备自动回退" : "Chat 主备自动回退",
            protocolName: proto.rawValue,
            sticky: true,
            recover_mode: "cooldown",
            default_model: "",
            rules: [
                RouteRule(
                    id: "rule-\(UUID().uuidString.prefix(8).lowercased())",
                    label: "默认主链路",
                    match_pattern: "*",
                    nodes: initialNodes
                )
            ]
        )
    }
}

struct RouteFailoverHop: Decodable, Equatable {
    let node_id: String
    let profile_name: String
    let status: Int?
    let reason: String
    let cooldown_sec: Int?
}

struct RouteOutcomeEvent: Decodable, Equatable {
    let timestamp: Int
    let route_id: String
    let node_id: String
    let profile_id: String
    let profile_name: String
    let requested_model: String
    let upstream_model: String
    let status: Int
    let ttfb_ms: Int
    let failovers: [RouteFailoverHop]
}

struct RouteCooldownInfo: Decodable, Equatable {
    let remaining_sec: Int
    let reason: String
}

struct RouteRuntimeStatus: Decodable, Equatable {
    var active: [String: RouteOutcomeEvent] = [:]
    var pins: [String: String] = [:]
    var cooldowns: [String: [String: RouteCooldownInfo]] = [:]
    var events: [RouteOutcomeEvent] = []
}

enum RouteSimulatedFault: Equatable, Hashable {
    case http(Int)
    case timeout
    case network

    var label: String {
        switch self {
        case .http(let code): "HTTP \(code)"
        case .timeout: "超时"
        case .network: "断网"
        }
    }
}

struct RouteSimulationStep: Equatable {
    enum Status: Equatable {
        case hit
        case tripped
        case errorStop
        case skippedModel
        case disabled
        case standby
    }

    let nodeID: String
    let profileName: String
    let status: Status
    let reason: String
    let cooldownSec: Int
    let mappedModel: String
}

struct RouteSimulationResult: Equatable {
    let matchedRuleID: String?
    let steps: [RouteSimulationStep]
    let finalNodeID: String?
    let finalModel: String
    let summary: String

    func step(for nodeID: String) -> RouteSimulationStep? {
        steps.first { $0.nodeID == nodeID }
    }
}

enum RouteSimulator {
    static func globMatch(_ text: String, pattern: String) -> Bool {
        let t = Array(text.lowercased())
        let p = Array(pattern.lowercased())
        var ti = 0, pi = 0
        var star: Int? = nil
        var matchIdx = 0
        while ti < t.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == t[ti]) {
                ti += 1; pi += 1
            } else if pi < p.count && p[pi] == "*" {
                star = pi; matchIdx = ti; pi += 1
            } else if let s = star {
                pi = s + 1; matchIdx += 1; ti = matchIdx
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" { pi += 1 }
        return pi == p.count
    }

    static func modelMatchesPattern(_ model: String, pattern: String) -> Bool {
        let pat = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if pat.isEmpty || pat == "*" { return true }
        if model.isEmpty { return false }
        return pat.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .contains { globMatch(model, pattern: $0) }
    }

    static func nodeSupportsModel(_ node: RouteNode, requested: String) -> Bool {
        guard node.enabled else { return false }
        if node.allowed_models.isEmpty || requested.isEmpty { return true }
        if node.model_map[requested] != nil { return true }
        return node.allowed_models.contains { modelMatchesPattern(requested, pattern: $0) }
    }

    static func resolveUpstreamModel(_ node: RouteNode, requested: String) -> String {
        if !requested.isEmpty, let mapped = node.model_map[requested], !mapped.isEmpty { return mapped }
        if let mapped = node.model_map["*"], !mapped.isEmpty { return mapped }
        return requested
    }

    static func selectRule(in route: RouteConfig, requested: String) -> RouteRule? {
        var wildcard: RouteRule?
        for rule in route.rules {
            let pat = rule.match_pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            if pat.isEmpty || pat == "*" {
                if wildcard == nil { wildcard = rule }
                continue
            }
            if modelMatchesPattern(requested, pattern: pat) { return rule }
        }
        return wildcard ?? route.rules.first
    }

    static func simulate(
        route: RouteConfig,
        requestedModel: String,
        faults: [String: RouteSimulatedFault],
        profileNames: [String: String],
        pinnedNodeID: String? = nil
    ) -> RouteSimulationResult {
        guard let rule = selectRule(in: route, requested: requestedModel) else {
            return RouteSimulationResult(matchedRuleID: nil, steps: [], finalNodeID: nil, finalModel: "", summary: "没有匹配的路由规则")
        }
        var nodes = rule.nodes
        if let pinnedNodeID, let idx = nodes.firstIndex(where: { $0.id == pinnedNodeID }) {
            let item = nodes.remove(at: idx)
            nodes.insert(item, at: 0)
        }
        var steps: [RouteSimulationStep] = []
        var finalNodeID: String?
        var finalModel = ""
        for node in nodes {
            let pname = profileNames[node.profile_id] ?? node.profile_id
            if finalNodeID != nil {
                steps.append(.init(nodeID: node.id, profileName: pname, status: .standby, reason: "待命（前置节点已命中）", cooldownSec: 0, mappedModel: ""))
                continue
            }
            if !node.enabled {
                steps.append(.init(nodeID: node.id, profileName: pname, status: .disabled, reason: "节点已停用", cooldownSec: 0, mappedModel: ""))
                continue
            }
            if !nodeSupportsModel(node, requested: requestedModel) {
                steps.append(.init(nodeID: node.id, profileName: pname, status: .skippedModel, reason: "不在该 API 白名单内", cooldownSec: 0, mappedModel: ""))
                continue
            }
            let mapped = resolveUpstreamModel(node, requested: requestedModel)
            guard let fault = faults[node.id] else {
                finalNodeID = node.id
                finalModel = mapped
                let suffix = !mapped.isEmpty && mapped != requestedModel ? " · 改写为 \(mapped)" : ""
                steps.append(.init(nodeID: node.id, profileName: pname, status: .hit, reason: "命中\(suffix)", cooldownSec: 0, mappedModel: mapped))
                continue
            }
            let fb = node.fallback
            switch fault {
            case .timeout:
                if fb.on_timeout {
                    steps.append(.init(nodeID: node.id, profileName: pname, status: .tripped, reason: "首字节超时 · 冷却 \(fb.cooldown_5xx_sec)s → 回退", cooldownSec: fb.cooldown_5xx_sec, mappedModel: mapped))
                } else {
                    steps.append(.init(nodeID: node.id, profileName: pname, status: .errorStop, reason: "超时不回退（直接返回）", cooldownSec: 0, mappedModel: mapped))
                    return finalize(rule: rule, requested: requestedModel, steps: steps, finalNodeID: nil, finalModel: "")
                }
            case .network:
                if fb.on_network {
                    steps.append(.init(nodeID: node.id, profileName: pname, status: .tripped, reason: "网络不可达 · 冷却 \(fb.cooldown_5xx_sec)s → 回退", cooldownSec: fb.cooldown_5xx_sec, mappedModel: mapped))
                } else {
                    steps.append(.init(nodeID: node.id, profileName: pname, status: .errorStop, reason: "网络错误直接返回", cooldownSec: 0, mappedModel: mapped))
                    return finalize(rule: rule, requested: requestedModel, steps: steps, finalNodeID: nil, finalModel: "")
                }
            case .http(let code):
                if code != 400 && code != 422 && fb.on_status.contains(code) {
                    let cd = (code == 401 || code == 402 || code == 403) ? fb.cooldown_402_sec : (code == 429 ? fb.cooldown_429_sec : fb.cooldown_5xx_sec)
                    steps.append(.init(nodeID: node.id, profileName: pname, status: .tripped, reason: "HTTP \(code) · 冷却 \(formatDuration(cd)) → 回退", cooldownSec: cd, mappedModel: mapped))
                } else {
                    steps.append(.init(nodeID: node.id, profileName: pname, status: .errorStop, reason: "HTTP \(code)（客户端错误，直接返回不回退）", cooldownSec: 0, mappedModel: mapped))
                    return finalize(rule: rule, requested: requestedModel, steps: steps, finalNodeID: nil, finalModel: "")
                }
            }
        }
        return finalize(rule: rule, requested: requestedModel, steps: steps, finalNodeID: finalNodeID, finalModel: finalModel)
    }

    static func formatDuration(_ seconds: Int) -> String {
        if seconds >= 3600 { return "\(seconds / 3600)h" }
        if seconds >= 60 { return "\(seconds / 60)m" }
        return "\(seconds)s"
    }

    private static func finalize(rule: RouteRule, requested: String, steps: [RouteSimulationStep], finalNodeID: String?, finalModel: String) -> RouteSimulationResult {
        let modelTitle = requested.isEmpty ? "默认模型" : requested
        let summary: String
        if let finalNodeID, let hit = steps.first(where: { $0.nodeID == finalNodeID }) {
            let tripped = steps.filter { $0.status == .tripped }
            let mappedSuffix = !finalModel.isEmpty && finalModel != requested ? " (\(finalModel))" : ""
            if tripped.isEmpty {
                summary = "\(modelTitle)：直连命中 \(hit.profileName)\(mappedSuffix)"
            } else {
                let chain = tripped.map { "\($0.profileName)(\($0.reason.split(separator: " ").first ?? ""))" }.joined(separator: " → ")
                summary = "\(modelTitle)：\(chain) ↪ 命中 \(hit.profileName)\(mappedSuffix)"
            }
        } else {
            summary = "\(modelTitle)：所有候选节点均不可用或已终止"
        }
        return RouteSimulationResult(matchedRuleID: rule.id, steps: steps, finalNodeID: finalNodeID, finalModel: finalModel, summary: summary)
    }
}

/// Manages the lifecycle of the loopback `route-proxy-serve` Python process on macOS.
@MainActor
final class RouteProxyController {
    private struct Handshake: Decodable {
        let pid: Int32
        let port: Int
        let client_token: String
        let control_token: String
    }

    private var process: Process?
    private var stdinPipe: Pipe?
    private var handshake: Handshake?
    private var startTask: Task<Void, Error>?

    var isRunning: Bool {
        process?.isRunning == true && handshake != nil
    }

    func ensureStarted(backend: BackendClient) async throws {
        if isRunning { return }
        if let existing = startTask {
            try await existing.value
            return
        }
        let task = Task<Void, Error> {
            defer { self.startTask = nil }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: backend.pythonPath)
            proc.arguments = ["-u", "-I", backend.scriptURL.path, "route-proxy-serve"]
            var env = ProcessInfo.processInfo.environment
            env["PYTHONUNBUFFERED"] = "1"
            proc.environment = env
            let stdin = Pipe()
            let stdout = Pipe()
            let stderr = Pipe()
            proc.standardInput = stdin
            proc.standardOutput = stdout
            proc.standardError = stderr
            try proc.run()
            let info: Handshake = try await Task.detached(priority: .userInitiated) {
                var buffer = Data()
                let handle = stdout.fileHandleForReading
                while buffer.count < 16384 {
                    let chunk = handle.readData(ofLength: 1)
                    if chunk.isEmpty { break }
                    if chunk[0] == 0x0A { break }
                    buffer.append(chunk)
                }
                guard !buffer.isEmpty else {
                    let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    throw NSError(domain: "RouteProxy", code: 1, userInfo: [NSLocalizedDescriptionKey: err.isEmpty ? "本地路由代理启动失败。" : err])
                }
                return try JSONDecoder().decode(Handshake.self, from: buffer)
            }.value
            self.process = proc
            self.stdinPipe = stdin
            self.handshake = info
        }
        startTask = task
        try await task.value
    }

    func stop() {
        try? stdinPipe?.fileHandleForWriting.close()
        if let proc = process, proc.isRunning { proc.terminate() }
        process = nil
        stdinPipe = nil
        handshake = nil
    }

    func reload() async {
        guard let handshake, process?.isRunning == true else { return }
        _ = try? await controlRequest(method: "POST", path: "/_workbench/reload", body: nil, handshake: handshake)
    }

    func fetchStatus(routeID: String? = nil) async -> RouteRuntimeStatus? {
        guard let handshake, process?.isRunning == true else { return nil }
        let path = routeID.map { "/_workbench/status?route_id=\($0)" } ?? "/_workbench/status"
        guard let data = try? await controlRequest(method: "GET", path: path, body: nil, handshake: handshake) else { return nil }
        return try? JSONDecoder().decode(RouteRuntimeStatus.self, from: data)
    }

    func pinNode(routeID: String, nodeID: String?) async -> RouteRuntimeStatus? {
        guard let handshake, process?.isRunning == true else { return nil }
        let body = try? JSONSerialization.data(withJSONObject: ["route_id": routeID, "node_id": nodeID as Any])
        guard let data = try? await controlRequest(method: "POST", path: "/_workbench/pin", body: body, handshake: handshake) else { return nil }
        return try? JSONDecoder().decode(RouteRuntimeStatus.self, from: data)
    }

    func resetCooldowns(routeID: String?) async -> RouteRuntimeStatus? {
        guard let handshake, process?.isRunning == true else { return nil }
        let body = try? JSONSerialization.data(withJSONObject: ["route_id": routeID as Any])
        guard let data = try? await controlRequest(method: "POST", path: "/_workbench/reset-cooldowns", body: body, handshake: handshake) else { return nil }
        return try? JSONDecoder().decode(RouteRuntimeStatus.self, from: data)
    }

    private func controlRequest(method: String, path: String, body: Data?, handshake: Handshake) async throws -> Data {
        guard let url = URL(string: "http://127.0.0.1:\(handshake.port)\(path)") else { throw URLError(.badURL) }
        var req = URLRequest(url: url, timeoutInterval: 4)
        req.httpMethod = method
        req.setValue(handshake.control_token, forHTTPHeaderField: "X-Workbench-Control")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (data, _) = try await session.data(for: req)
        return data
    }
}
