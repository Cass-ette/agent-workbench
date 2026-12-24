import Foundation
import SwiftUI

struct EffortOptions: Equatable {
    let levels: [String]
    let source: String

    init(client: ClientKind, gateway: String, model: String, declared: [String]? = nil) {
        if let declared {
            levels = ReasoningEffort.levels.filter { $0 == "default" || declared.contains($0) }
            source = "模型目录声明"
        } else if client == .codex && gateway == "https://open.bigmodel.cn/api/v1" && model == "glm-5.3" {
            levels = ["default", "low", "high", "max"]
            source = "智谱 Responses · 内置参考"
        } else {
            levels = ReasoningEffort.levels
            source = "目录未声明 · 手动档位未经验证"
        }
    }

    func effective(_ value: String) -> String { levels.contains(value) ? value : "default" }
}

enum ReasoningEffort {
    static let levels = ["default", "low", "medium", "high", "xhigh", "max"]
    static func label(_ value: String) -> String { value == "default" ? "客户端默认" : value }
    static func command(client: ClientKind, level: String) -> String? {
        guard levels.contains(level) else { return nil }
        if level == "default" { return client == .codex ? "/model" : "/effort" }
        return client == .codex ? "/model --reasoning=\(level)" : "/effort \(level)"
    }
    static func key(client: ClientKind, profile: String, model: String, gateway: String = "", agyProtocol: String = "openai") -> String {
        var parts = [client.rawValue, profile, model]
        if !gateway.isEmpty { parts.append(gateway) }
        if client == .agy && agyProtocol != "openai" { parts.append(agyProtocol) }
        return String(decoding: try! JSONEncoder().encode(parts), as: UTF8.self)
    }

    static func scoped(_ saved: [String: String], gateways: [String: String], protocols: [String: String]) -> [String: String] {
        var result = saved
        for (old, value) in saved {
            guard let parts = try? JSONDecoder().decode([String].self, from: Data(old.utf8)), parts.count == 3,
                  let client = ClientKind(rawValue: parts[0]), let gateway = gateways[parts[1]], !gateway.isEmpty else { continue }
            let scoped = key(client: client, profile: parts[1], model: parts[2], gateway: gateway, agyProtocol: protocols[parts[1]] ?? "openai")
            result[scoped] = saved[scoped] ?? value
            result.removeValue(forKey: old)
        }
        return result
    }
}

struct ReasoningEffortSlider: View {
    @Binding var value: String
    let options: EffortOptions
    var label = "思考强度"
    var body: some View {
        let levels = options.levels
        let effective = options.effective(value)
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text(label).font(.headline); Spacer(); Text(ReasoningEffort.label(effective)).monospaced() }
            if levels.count > 1 {
                Slider(value: Binding(get: { Double(levels.firstIndex(of: effective) ?? 0) },
                                      set: { value = levels[Int($0.rounded())] }),
                       in: 0...Double(levels.count - 1), step: 1)
                    .accessibilityLabel(label).accessibilityValue(ReasoningEffort.label(effective))
            }
            HStack {
                ForEach(levels, id: \.self) { level in
                    Button(level == "default" ? "默认" : level) { value = level }
                        .buttonStyle(.plain).font(.caption2).frame(maxWidth: .infinity)
                        .foregroundStyle(effective == level ? Color.accentColor : Color.secondary)
                }
            }
            if effective != value { Text("旧选择 \(value) 不在当前档位中，暂不额外指定。").font(.caption).foregroundStyle(.orange) }
            Text(options.source + (levels.count == 1 ? " · 暂无兼容档位" : " · 以客户端实际支持为准"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct CurrentSessionReasoning: View {
    @ObservedObject var model: ManagerModel
    let session: TerminalSession
    @State private var presented = false
    @State private var level = "default"
    var body: some View {
        Button { presented.toggle() } label: { Label("思考强度", systemImage: "slider.horizontal.3") }
            .buttonStyle(.borderless)
            .disabled(!session.isRunning)
            .popover(isPresented: $presented) {
                VStack(alignment: .leading, spacing: 14) {
                    ReasoningEffortSlider(value: $level, options: session.effortOptions, label: "当前会话 · \(session.client.title)")
                    Text("明确档位只调整强度，保留模型；客户端默认会打开原生设置。命令会填入当前终端，请在 CLI 输入框确认后按回车；由客户端确认生效。")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(ReasoningEffort.command(client: session.client, level: level) ?? "").font(.system(.caption, design: .monospaced))
                    if session.client == .codex {
                        Text("Codex 原生目录未收录的第三方模型可能拒绝 /model。若提示 Model unavailable，请设置该模型的启动默认强度，再自行结束并按原配置恢复对话；无需创建分支。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if session.client == .claude {
                        Text("Claude 可能把 /effort 选择保存为其默认值；系统 CLI 会话也遵循客户端自身规则。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button("填入当前终端") {
                        model.insertReasoningCommand(sessionID: session.id, level: level)
                        presented = false
                    }.buttonStyle(.borderedProminent)
                }.padding(18).frame(width: 350)
            }
    }
}
