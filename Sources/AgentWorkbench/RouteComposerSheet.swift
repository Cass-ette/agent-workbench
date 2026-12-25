import SwiftUI

/// Scratch-inspired interlocking modular block silhouette with a calm, crisp workbench feel.
struct ScratchBlockShape: Shape {
    var hasTopNotch: Bool
    var hasBottomTab: Bool
    var cornerRadius: CGFloat = 9

    func path(in rect: CGRect) -> Path {
        let r = min(cornerRadius, rect.height / 3)
        let notchStart: CGFloat = 22
        let notchW: CGFloat = 26
        let notchD: CGFloat = 5
        let slope: CGFloat = 4

        var p = Path()
        p.move(to: CGPoint(x: rect.minX + r, y: rect.minY))

        if hasTopNotch {
            p.addLine(to: CGPoint(x: rect.minX + notchStart, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.minX + notchStart + slope, y: rect.minY + notchD))
            p.addLine(to: CGPoint(x: rect.minX + notchStart + notchW - slope, y: rect.minY + notchD))
            p.addLine(to: CGPoint(x: rect.minX + notchStart + notchW, y: rect.minY))
        }

        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addArc(center: CGPoint(x: rect.maxX - r, y: rect.minY + r), radius: r, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        p.addArc(center: CGPoint(x: rect.maxX - r, y: rect.maxY - r), radius: r, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)

        if hasBottomTab {
            p.addLine(to: CGPoint(x: rect.minX + notchStart + notchW, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX + notchStart + notchW - slope, y: rect.maxY + notchD))
            p.addLine(to: CGPoint(x: rect.minX + notchStart + slope, y: rect.maxY + notchD))
            p.addLine(to: CGPoint(x: rect.minX + notchStart, y: rect.maxY))
        }

        p.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        p.addArc(center: CGPoint(x: rect.minX + r, y: rect.maxY - r), radius: r, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addArc(center: CGPoint(x: rect.minX + r, y: rect.minY + r), radius: r, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.closeSubpath()
        return p
    }
}

struct RouteComposerSheet: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workbenchPalette) private var palette

    @State private var draft: RouteConfig
    @State private var selectedRuleID: String
    @State private var simModel: String = ""
    @State private var simFaults: [String: RouteSimulatedFault] = [:]
    @State private var expandedModelsNodeID: String?
    @State private var expandedAliasNodeID: String?
    @State private var newWhitelistText: String = ""
    @State private var newAliasSrc: String = ""
    @State private var newAliasDst: String = ""
    @State private var dropTargetedRuleID: String?
    @State private var dropTargetedNodeID: String?
    @State private var saving = false
    @State private var errorMessage = ""

    init(model: ManagerModel) {
        self.model = model
        let existing = model.editingRouteID.flatMap { id in model.routes.first { $0.id == id } }
        let initial = existing ?? model.routes.first ?? RouteConfig.draft(protocol: model.activeClient == .codex ? .openaiResponses : .anthropic, profiles: model.profiles)
        _draft = State(initialValue: initial)
        _selectedRuleID = State(initialValue: initial.rules.first?.id ?? "")
        let firstModel = initial.default_model.isEmpty
            ? (initial.rules.first?.nodes.first?.allowed_models.first ?? (initial.routeProtocol == .openaiResponses ? "gpt-5.4" : "claude-opus-4-6"))
            : initial.default_model
        _simModel = State(initialValue: firstModel)
    }

    private var profileNames: [String: String] {
        Dictionary(uniqueKeysWithValues: model.profiles.map { ($0.id, $0.name) })
    }

    private var simulation: RouteSimulationResult {
        RouteSimulator.simulate(route: draft, requestedModel: simModel, faults: simFaults, profileNames: profileNames)
    }

    var body: some View {
        VStack(spacing: 0) {
            topHeader
            Divider()
            HStack(spacing: 0) {
                leftRail
                Divider()
                canvasArea
            }
            Divider()
            simulatorFooter
        }
        .frame(width: 960, height: 670)
        .background(palette.color("base"))
    }

    private var topHeader: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("本地 API 路由编排")
                    .font(.system(size: 14, weight: .semibold))
                Text("积木式串联多个 API 配置、白名单与自动回退；仅监听 127.0.0.1，Key 留在系统钥匙串")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Picker("协议", selection: Binding(
                get: { draft.routeProtocol },
                set: { draft.routeProtocol = $0 }
            )) {
                ForEach(RouteProtocol.allCases) { proto in
                    Text(proto.title).tag(proto)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 320)
            .controlSize(.small)

            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary).frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(palette.color("mantle"))
    }

    private var leftRail: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Saved routes list
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("已保存路由").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        let fresh = RouteConfig.draft(protocol: draft.routeProtocol, profiles: model.profiles)
                        draft = fresh
                        selectedRuleID = fresh.rules.first?.id ?? ""
                        simFaults = [:]
                        errorMessage = ""
                    } label: {
                        Label("新建", systemImage: "plus").font(.caption)
                    }
                    .buttonStyle(.borderless)
                }
                if model.routes.isEmpty {
                    Text("保存后即可在左侧栏直接选用")
                        .font(.caption2).foregroundStyle(.tertiary).padding(.vertical, 4)
                } else {
                    VStack(spacing: 3) {
                        ForEach(model.routes) { route in
                            let active = route.id == draft.id
                            HStack(spacing: 6) {
                                Button {
                                    draft = route
                                    selectedRuleID = route.rules.first?.id ?? ""
                                    simFaults = [:]
                                    errorMessage = ""
                                } label: {
                                    HStack(spacing: 6) {
                                        Circle().fill(palette.color(active ? "accent" : "overlay0")).frame(width: 6, height: 6)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(route.name).font(.system(size: 12, weight: active ? .semibold : .regular)).lineLimit(1)
                                            Text("\(route.routeProtocol.shortLabel) · \(route.totalNodeCount) 节点")
                                                .font(.caption2).foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 8).padding(.vertical, 5)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Button {
                                    Task {
                                        await model.deleteRoute(route.id)
                                        if draft.id == route.id {
                                            let next = model.routes.first ?? RouteConfig.draft(profiles: model.profiles)
                                            draft = next
                                            selectedRuleID = next.rules.first?.id ?? ""
                                        }
                                    }
                                } label: {
                                    Image(systemName: "trash").font(.system(size: 10)).foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("删除路由方案「\(route.name)」")
                            }
                            .background(active ? palette.color("surface0") : .clear, in: RoundedRectangle(cornerRadius: 7))
                        }
                    }
                }
            }

            Divider()

            // Scratch Block Tray
            VStack(alignment: .leading, spacing: 8) {
                Text("积木组件箱")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("拖入右侧画布，或点击直接拼到当前链路末尾")
                    .font(.caption2).foregroundStyle(.tertiary)

                // Rule Hat Block template
                Button {
                    addRule(pattern: draft.routeProtocol == .anthropic ? "claude-haiku-*" : "gpt-5*-mini", label: "轻量模型分流")
                } label: {
                    trayBlock(color: palette.color("accent"), icon: "line.3.horizontal.decrease.circle", title: "模型分流帽块", subtitle: "按模型通配走独立链路", isHat: true)
                }
                .buttonStyle(.plain)

                // Provider blocks for every real KeyProfile
                ScrollView {
                    VStack(spacing: 8) {
                        if model.profiles.isEmpty {
                            Text("请先在左侧添加真实 API 调用配置")
                                .font(.caption2).foregroundStyle(.secondary)
                                .padding(8)
                        } else {
                            ForEach(model.profiles) { profile in
                                let card = trayBlock(
                                    color: palette.color("green"),
                                    icon: "server.rack",
                                    title: profile.name,
                                    subtitle: profile.gateway ?? model.defaultGateway,
                                    isHat: false
                                )
                                Button {
                                    appendProvider(profile.id, toRule: selectedRuleID.isEmpty ? draft.rules.first?.id : selectedRuleID)
                                } label: { card }
                                .buttonStyle(.plain)
                                .draggable("tray-profile:\(profile.id)") {
                                    card.frame(width: 196)
                                }
                            }
                        }
                    }
                    .padding(.bottom, 8)
                }
            }
        }
        .padding(12)
        .frame(width: 232)
        .background(palette.color("mantle").opacity(0.6))
    }

    private func trayBlock(color: Color, icon: String, title: String, subtitle: String, isHat: Bool) -> some View {
        HStack(spacing: 8) {
            Rectangle().fill(color).frame(width: 3.5)
            Image(systemName: icon).font(.system(size: 12)).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(subtitle).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 2)
            Image(systemName: "plus").font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .padding(.trailing, 8).padding(.vertical, 6)
        .background(palette.color("surface0").opacity(0.75))
        .clipShape(ScratchBlockShape(hasTopNotch: !isHat, hasBottomTab: true, cornerRadius: 7))
        .overlay(ScratchBlockShape(hasTopNotch: !isHat, hasBottomTab: true, cornerRadius: 7).stroke(palette.color("surface2").opacity(0.7), lineWidth: 1))
    }

    private var canvasArea: some View {
        VStack(spacing: 0) {
            // Route name + sticky policy bar
            HStack(spacing: 12) {
                TextField("路由方案名称，如 Claude 主备自动回退", text: $draft.name)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
                TextField("默认模型（可选）", text: $draft.default_model)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 180)
                Toggle(isOn: $draft.sticky) {
                    Text("粘性优先（保 Prompt Cache）").font(.caption)
                }
                .toggleStyle(.checkbox)
                Spacer()
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(palette.color("mantle").opacity(0.35))

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(Array(draft.rules.enumerated()), id: \.element.id) { ruleIdx, rule in
                        ruleStackView(ruleIdx: ruleIdx, rule: rule)
                    }
                }
                .padding(18)
            }
        }
    }

    private func ruleStackView(ruleIdx: Int, rule: RouteRule) -> some View {
        let isMatched = simulation.matchedRuleID == rule.id
        let isRuleDropTarget = dropTargetedRuleID == rule.id
        return VStack(alignment: .leading, spacing: 0) {
            // 1. Entry Hat Block
            HStack(spacing: 10) {
                Rectangle().fill(palette.color("accent")).frame(width: 4)
                Image(systemName: "line.3.horizontal.decrease.circle.fill")
                    .font(.system(size: 13)).foregroundStyle(palette.color("accent"))
                Text("当模型匹配").font(.system(size: 12, weight: .semibold))
                TextField("* 或 claude-opus-*", text: Binding(
                    get: { draft.rules[safe: ruleIdx]?.match_pattern ?? "*" },
                    set: { if draft.rules.indices.contains(ruleIdx) { draft.rules[ruleIdx].match_pattern = $0 } }
                ))
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(palette.color("base"), in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(palette.color("surface2"), lineWidth: 1))
                .frame(width: 170)

                TextField("规则说明", text: Binding(
                    get: { draft.rules[safe: ruleIdx]?.label ?? "" },
                    set: { if draft.rules.indices.contains(ruleIdx) { draft.rules[ruleIdx].label = $0 } }
                ))
                .textFieldStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 120)

                Spacer()

                if isMatched {
                    Text("演练命中")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.color("accent"))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(palette.color("accent").opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                }
                if draft.rules.count > 1 {
                    Button {
                        draft.rules.remove(at: ruleIdx)
                        if selectedRuleID == rule.id { selectedRuleID = draft.rules.first?.id ?? "" }
                    } label: {
                        Image(systemName: "trash").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.trailing, 12).frame(minHeight: 40)
            .background(palette.color("surface0").opacity(0.95))
            .clipShape(ScratchBlockShape(hasTopNotch: false, hasBottomTab: true, cornerRadius: 9))
            .overlay(ScratchBlockShape(hasTopNotch: false, hasBottomTab: true, cornerRadius: 9)
                .stroke(isMatched ? palette.color("accent").opacity(0.8) : palette.color("surface2"), lineWidth: 1))
            .onTapGesture { selectedRuleID = rule.id }
            .zIndex(Double(rule.nodes.count * 2 + 10))

            // 2. Interlocking Provider Blocks + Fallback Connector Blocks
            ForEach(Array(rule.nodes.enumerated()), id: \.element.id) { nodeIdx, node in
                providerBlockView(ruleIdx: ruleIdx, nodeIdx: nodeIdx, node: node, totalNodes: rule.nodes.count)
                    .zIndex(Double((rule.nodes.count - nodeIdx) * 2 + 1))

                if nodeIdx < rule.nodes.count - 1 {
                    fallbackConnectorView(ruleIdx: ruleIdx, nodeIdx: nodeIdx, node: node)
                        .zIndex(Double((rule.nodes.count - nodeIdx) * 2))
                }
            }

            // 3. Snap Receiver Slot
            HStack(spacing: 8) {
                Image(systemName: "plus.circle.dashed").font(.system(size: 13))
                    .foregroundStyle(isRuleDropTarget ? palette.color("accent") : .secondary)
                Text(rule.nodes.isEmpty ? "从左侧积木箱拖入或点击 API 节点，组成主备链路" : "拖入 API 积木添加第 #\(rule.nodes.count + 1) 级回退")
                    .font(.caption)
                    .foregroundStyle(isRuleDropTarget ? palette.color("accent") : .secondary)
                Spacer()
                if let first = model.profiles.first {
                    Menu("+ 拼入 API") {
                        ForEach(model.profiles) { prof in
                            Button(prof.name) { appendProvider(prof.id, toRule: rule.id) }
                        }
                    }
                    .menuStyle(.borderlessButton).fixedSize().font(.caption)
                    .accessibilityLabel("拼入 \(first.name)")
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(isRuleDropTarget ? palette.color("accent").opacity(0.12) : palette.color("mantle").opacity(0.45))
            .clipShape(ScratchBlockShape(hasTopNotch: true, hasBottomTab: false, cornerRadius: 9))
            .overlay(ScratchBlockShape(hasTopNotch: true, hasBottomTab: false, cornerRadius: 9)
                .stroke(isRuleDropTarget ? palette.color("accent") : palette.color("surface2").opacity(0.75), style: StrokeStyle(lineWidth: 1, dash: [5, 3])))
            .dropDestination(for: String.self) { items, _ in
                handleBlockDrop(items: items, targetRuleIdx: ruleIdx, targetNodeIdx: rule.nodes.count)
            } isTargeted: { targeted in
                dropTargetedRuleID = targeted ? rule.id : (dropTargetedRuleID == rule.id ? nil : dropTargetedRuleID)
            }
        }
    }

    private func providerBlockView(ruleIdx: Int, nodeIdx: Int, node: RouteNode, totalNodes: Int) -> some View {
        let step = simulation.matchedRuleID == draft.rules[safe: ruleIdx]?.id ? simulation.step(for: node.id) : nil
        let accentName: String = {
            switch step?.status {
            case .hit: return "green"
            case .tripped: return "peach"
            case .errorStop: return "red"
            case .disabled, .skippedModel: return "overlay0"
            default: return node.guardrail == "confirm" ? "red" : "green"
            }
        }()
        let stripe = palette.color(accentName)
        let isDropTarget = dropTargetedNodeID == node.id
        let prof = model.profiles.first { $0.id == node.profile_id }
        let cachedModels = prof.map { model.cachedModels(for: $0) } ?? []

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal").font(.system(size: 11)).foregroundStyle(.tertiary)
                Text("#\(nodeIdx + 1)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(stripe)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(stripe.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))

                Picker("上游配置", selection: Binding(
                    get: { draft.rules[safe: ruleIdx]?.nodes[safe: nodeIdx]?.profile_id ?? node.profile_id },
                    set: { if draft.rules.indices.contains(ruleIdx), draft.rules[ruleIdx].nodes.indices.contains(nodeIdx) { draft.rules[ruleIdx].nodes[nodeIdx].profile_id = $0 } }
                )) {
                    ForEach(model.profiles) { p in
                        Text(p.name).tag(p.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 185)
                .controlSize(.small)

                // Whitelist toggle chip
                Button {
                    expandedModelsNodeID = expandedModelsNodeID == node.id ? nil : node.id
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "checklist").font(.system(size: 10))
                        Text(node.allowed_models.isEmpty ? "全部模型" : "仅 \(node.allowed_models.count) 个模型")
                    }
                    .font(.caption2)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(palette.color("base"), in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)

                // Model alias map toggle chip
                Button {
                    expandedAliasNodeID = expandedAliasNodeID == node.id ? nil : node.id
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.left.arrow.right").font(.system(size: 10))
                        Text(node.model_map.isEmpty ? "别名映射" : "\(node.model_map.count) 条改写")
                    }
                    .font(.caption2)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(palette.color("base"), in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)

                // Timeout chip
                HStack(spacing: 3) {
                    Text("超时").font(.caption2).foregroundStyle(.secondary)
                    TextField("20", value: Binding(
                        get: { draft.rules[safe: ruleIdx]?.nodes[safe: nodeIdx]?.timeout_sec ?? 20 },
                        set: { if draft.rules.indices.contains(ruleIdx), draft.rules[ruleIdx].nodes.indices.contains(nodeIdx) { draft.rules[ruleIdx].nodes[nodeIdx].timeout_sec = max(3, min(300, $0)) } }
                    ), format: .number)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(width: 28).multilineTextAlignment(.center)
                    .padding(.vertical, 2)
                    .background(palette.color("base"), in: RoundedRectangle(cornerRadius: 4))
                    Text("s").font(.caption2).foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                // Reorder & remove controls
                Button { moveNode(ruleIdx: ruleIdx, from: nodeIdx, to: nodeIdx - 1) } label: {
                    Image(systemName: "chevron.up").font(.system(size: 10))
                }.buttonStyle(.plain).disabled(nodeIdx == 0)
                Button { moveNode(ruleIdx: ruleIdx, from: nodeIdx, to: nodeIdx + 1) } label: {
                    Image(systemName: "chevron.down").font(.system(size: 10))
                }.buttonStyle(.plain).disabled(nodeIdx >= totalNodes - 1)
                Toggle("", isOn: Binding(
                    get: { draft.rules[safe: ruleIdx]?.nodes[safe: nodeIdx]?.enabled ?? true },
                    set: { if draft.rules.indices.contains(ruleIdx), draft.rules[ruleIdx].nodes.indices.contains(nodeIdx) { draft.rules[ruleIdx].nodes[nodeIdx].enabled = $0 } }
                )).labelsHidden().toggleStyle(.switch).controlSize(.mini)
                Button {
                    draft.rules[ruleIdx].nodes.remove(at: nodeIdx)
                } label: {
                    Image(systemName: "xmark").font(.system(size: 10)).foregroundStyle(.secondary)
                }.buttonStyle(.plain)
            }

            // Simulation trigger pills + live status readout
            HStack(spacing: 6) {
                Text("演练故障：").font(.caption2).foregroundStyle(.tertiary)
                ForEach([RouteSimulatedFault.http(402), .http(429), .http(503), .timeout, .http(400)], id: \.self) { fault in
                    let active = simFaults[node.id] == fault
                    Button(fault.label) {
                        simFaults[node.id] = active ? nil : fault
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(active ? palette.color("onAccent") : .secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(active ? palette.color(fault == .http(400) ? "red" : "peach") : palette.color("base"), in: RoundedRectangle(cornerRadius: 4))
                }
                Spacer()
                if let step {
                    Text(step.reason)
                        .font(.system(size: 11, weight: step.status == .hit ? .semibold : .regular))
                        .foregroundStyle(stripe)
                        .lineLimit(1)
                }
            }

            // Expandable partial model whitelist editor
            if expandedModelsNodeID == node.id {
                providerWhitelistPanel(ruleIdx: ruleIdx, nodeIdx: nodeIdx, node: node, cachedModels: cachedModels)
            }

            // Expandable model alias map editor
            if expandedAliasNodeID == node.id {
                providerAliasPanel(ruleIdx: ruleIdx, nodeIdx: nodeIdx, node: node)
            }
        }
        .padding(.leading, 14).padding(.trailing, 12).padding(.top, 12).padding(.bottom, 10)
        .background(palette.color("mantle"))
        .overlay(alignment: .leading) {
            Rectangle().fill(stripe).frame(width: 4)
        }
        .clipShape(ScratchBlockShape(hasTopNotch: true, hasBottomTab: true, cornerRadius: 9))
        .overlay(ScratchBlockShape(hasTopNotch: true, hasBottomTab: true, cornerRadius: 9)
            .stroke(isDropTarget ? palette.color("accent") : (step?.status == .hit ? palette.color("green").opacity(0.8) : palette.color("surface2")), lineWidth: isDropTarget || step?.status == .hit ? 1.4 : 1))
        .opacity(node.enabled ? 1.0 : 0.55)
        .draggable("node:\(ruleIdx):\(nodeIdx)") {
            Text("#\(nodeIdx + 1) \(profileNames[node.profile_id] ?? node.profile_id)")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(palette.color("surface0"), in: RoundedRectangle(cornerRadius: 6))
        }
        .dropDestination(for: String.self) { items, _ in
            handleBlockDrop(items: items, targetRuleIdx: ruleIdx, targetNodeIdx: nodeIdx)
        } isTargeted: { targeted in
            dropTargetedNodeID = targeted ? node.id : (dropTargetedNodeID == node.id ? nil : dropTargetedNodeID)
        }
    }

    private func providerWhitelistPanel(ruleIdx: Int, nodeIdx: Int, node: RouteNode, cachedModels: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("仅允许该 API 承担以下模型（留空表示全部模型均可用）：")
                .font(.caption2).foregroundStyle(.secondary)
            if !node.allowed_models.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(node.allowed_models, id: \.self) { m in
                            HStack(spacing: 4) {
                                Text(m).font(.system(size: 10.5, design: .monospaced))
                                Button {
                                    draft.rules[ruleIdx].nodes[nodeIdx].allowed_models.removeAll { $0 == m }
                                } label: { Image(systemName: "xmark").font(.system(size: 8)) }.buttonStyle(.plain)
                            }
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(palette.color("accent").opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                }
            }
            HStack(spacing: 6) {
                TextField("输入模型 ID（如 claude-opus-4-6）回车添加", text: $newWhitelistText)
                    .textFieldStyle(.roundedBorder).controlSize(.small)
                    .onSubmit { addWhitelistModel(ruleIdx: ruleIdx, nodeIdx: nodeIdx) }
                Button("添加") { addWhitelistModel(ruleIdx: ruleIdx, nodeIdx: nodeIdx) }.controlSize(.small)
            }
            if !cachedModels.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(cachedModels.prefix(16), id: \.self) { m in
                            let picked = node.allowed_models.contains(m)
                            Button(m) {
                                if picked {
                                    draft.rules[ruleIdx].nodes[nodeIdx].allowed_models.removeAll { $0 == m }
                                } else {
                                    draft.rules[ruleIdx].nodes[nodeIdx].allowed_models.append(m)
                                }
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10, design: .monospaced))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(picked ? palette.color("accent").opacity(0.2) : palette.color("base"), in: RoundedRectangle(cornerRadius: 4))
                        }
                    }
                }
            }
        }
        .padding(8)
        .background(palette.color("base").opacity(0.7), in: RoundedRectangle(cornerRadius: 6))
    }

    private func providerAliasPanel(ruleIdx: Int, nodeIdx: Int, node: RouteNode) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("将对外虚拟模型名自动改写为该上游的实际模型 ID：")
                .font(.caption2).foregroundStyle(.secondary)
            ForEach(node.model_map.keys.sorted(), id: \.self) { key in
                HStack(spacing: 6) {
                    Text(key).font(.system(size: 11, design: .monospaced))
                    Image(systemName: "arrow.right").font(.system(size: 9)).foregroundStyle(.secondary)
                    Text(node.model_map[key] ?? "").font(.system(size: 11, design: .monospaced)).foregroundStyle(palette.color("accent"))
                    Spacer()
                    Button {
                        draft.rules[ruleIdx].nodes[nodeIdx].model_map.removeValue(forKey: key)
                    } label: { Image(systemName: "trash").font(.system(size: 10)).foregroundStyle(.secondary) }.buttonStyle(.plain)
                }
            }
            HStack(spacing: 6) {
                TextField("请求模型（如 claude-opus-4-6）", text: $newAliasSrc).textFieldStyle(.roundedBorder).controlSize(.small)
                Text("→").foregroundStyle(.secondary)
                TextField("上游实际 ID（如 anthropic/claude-opus-4.6）", text: $newAliasDst).textFieldStyle(.roundedBorder).controlSize(.small)
                Button("添加") {
                    let s = newAliasSrc.trimmingCharacters(in: .whitespacesAndNewlines)
                    let d = newAliasDst.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty && !d.isEmpty {
                        draft.rules[ruleIdx].nodes[nodeIdx].model_map[s] = d
                        newAliasSrc = ""; newAliasDst = ""
                    }
                }.controlSize(.small)
            }
        }
        .padding(8)
        .background(palette.color("base").opacity(0.7), in: RoundedRectangle(cornerRadius: 6))
    }

    private func fallbackConnectorView(ruleIdx: Int, nodeIdx: Int, node: RouteNode) -> some View {
        let tripped = simulation.matchedRuleID == draft.rules[safe: ruleIdx]?.id && simulation.step(for: node.id)?.status == .tripped
        let fb = node.fallback
        return HStack(spacing: 8) {
            Rectangle().fill(palette.color("peach")).frame(width: 3.5)
            Image(systemName: "arrow.triangle.turn.up.right.diamond.fill")
                .font(.system(size: 11)).foregroundStyle(palette.color("peach"))
            Text("若首字节前失败：").font(.caption2).foregroundStyle(.secondary)

            statusToggleChip("402 欠费", active: fb.on_status.contains(402)) { toggleStatus(ruleIdx: ruleIdx, nodeIdx: nodeIdx, codes: [401, 402, 403]) }
            statusToggleChip("429 限流", active: fb.on_status.contains(429)) { toggleStatus(ruleIdx: ruleIdx, nodeIdx: nodeIdx, codes: [429]) }
            statusToggleChip("5xx 过载", active: fb.on_status.contains(503)) { toggleStatus(ruleIdx: ruleIdx, nodeIdx: nodeIdx, codes: [500, 502, 503, 504, 529]) }
            statusToggleChip("超时", active: fb.on_timeout) {
                draft.rules[ruleIdx].nodes[nodeIdx].fallback.on_timeout.toggle()
            }

            Spacer()

            Text("冷却 402:\(RouteSimulator.formatDuration(fb.cooldown_402_sec)) · 429:\(RouteSimulator.formatDuration(fb.cooldown_429_sec))")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
            if tripped {
                Text("↪ 已触发回退")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.color("peach"))
            }
        }
        .padding(.trailing, 12).frame(height: 32)
        .background(tripped ? palette.color("peach").opacity(0.14) : palette.color("surface0").opacity(0.6))
        .clipShape(ScratchBlockShape(hasTopNotch: true, hasBottomTab: true, cornerRadius: 6))
        .overlay(ScratchBlockShape(hasTopNotch: true, hasBottomTab: true, cornerRadius: 6)
            .stroke(tripped ? palette.color("peach").opacity(0.8) : palette.color("surface2").opacity(0.6), lineWidth: 1))
        .padding(.leading, 18)
    }

    private func statusToggleChip(_ label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(label, action: action)
            .buttonStyle(.plain)
            .font(.caption2)
            .foregroundStyle(active ? palette.color("peach") : .secondary)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(active ? palette.color("peach").opacity(0.16) : palette.color("base"), in: RoundedRectangle(cornerRadius: 4))
    }

    private var simulatorFooter: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.path.ecg").foregroundStyle(palette.color("accent"))
                Text("实时演练").font(.caption.weight(.semibold))
                TextField("测试模型 ID", text: $simModel)
                    .textFieldStyle(.roundedBorder).controlSize(.small)
                    .frame(width: 170)
                Text(simulation.summary)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(simulation.finalNodeID != nil ? palette.color("green") : palette.color("red"))
                    .lineLimit(1).truncationMode(.tail)
                Spacer()
                if !simFaults.isEmpty {
                    Button("清空故障") { simFaults = [:] }.buttonStyle(.borderless).font(.caption)
                }
            }
            if !errorMessage.isEmpty {
                Text(errorMessage).font(.caption).foregroundStyle(palette.color("red")).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Text("400/422 与流式吐字后断流绝不自动重放，避免重复调用工具。")
                    .font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                Button("取消") { dismiss() }
                Button(saving ? "保存中…" : "保存并启用路由") {
                    Task { await saveAndUse() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(saving || draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.totalNodeCount == 0)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(palette.color("mantle"))
    }

    private func addRule(pattern: String, label: String) {
        let newRule = RouteRule(
            id: "rule-\(UUID().uuidString.prefix(8).lowercased())",
            label: label,
            match_pattern: pattern,
            nodes: model.profiles.first.map { [RouteNode(id: "node-\(UUID().uuidString.prefix(8).lowercased())", profile_id: $0.id)] } ?? []
        )
        draft.rules.insert(newRule, at: 0)
        selectedRuleID = newRule.id
    }

    private func appendProvider(_ profileID: String, toRule ruleID: String?) {
        let targetIdx = ruleID.flatMap { id in draft.rules.firstIndex { $0.id == id } } ?? 0
        guard draft.rules.indices.contains(targetIdx) else { return }
        draft.rules[targetIdx].nodes.append(RouteNode(
            id: "node-\(UUID().uuidString.prefix(8).lowercased())",
            profile_id: profileID
        ))
    }

    private func moveNode(ruleIdx: Int, from: Int, to: Int) {
        guard draft.rules.indices.contains(ruleIdx),
              draft.rules[ruleIdx].nodes.indices.contains(from),
              draft.rules[ruleIdx].nodes.indices.contains(to) else { return }
        let item = draft.rules[ruleIdx].nodes.remove(at: from)
        draft.rules[ruleIdx].nodes.insert(item, at: to)
    }

    private func addWhitelistModel(ruleIdx: Int, nodeIdx: Int) {
        let clean = newWhitelistText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, draft.rules.indices.contains(ruleIdx), draft.rules[ruleIdx].nodes.indices.contains(nodeIdx) else { return }
        if !draft.rules[ruleIdx].nodes[nodeIdx].allowed_models.contains(clean) {
            draft.rules[ruleIdx].nodes[nodeIdx].allowed_models.append(clean)
        }
        newWhitelistText = ""
    }

    private func toggleStatus(ruleIdx: Int, nodeIdx: Int, codes: [Int]) {
        guard draft.rules.indices.contains(ruleIdx), draft.rules[ruleIdx].nodes.indices.contains(nodeIdx) else { return }
        var current = draft.rules[ruleIdx].nodes[nodeIdx].fallback.on_status
        let hasAny = codes.contains { current.contains($0) }
        if hasAny {
            current.removeAll { codes.contains($0) }
        } else {
            for c in codes where !current.contains(c) { current.append(c) }
        }
        draft.rules[ruleIdx].nodes[nodeIdx].fallback.on_status = current
    }

    private func handleBlockDrop(items: [String], targetRuleIdx: Int, targetNodeIdx: Int) -> Bool {
        defer { dropTargetedRuleID = nil; dropTargetedNodeID = nil }
        guard let payload = items.first, draft.rules.indices.contains(targetRuleIdx) else { return false }
        if payload.hasPrefix("tray-profile:") {
            let pid = String(payload.dropFirst("tray-profile:".count))
            let node = RouteNode(id: "node-\(UUID().uuidString.prefix(8).lowercased())", profile_id: pid)
            let clamped = min(targetNodeIdx, draft.rules[targetRuleIdx].nodes.count)
            draft.rules[targetRuleIdx].nodes.insert(node, at: clamped)
            return true
        }
        if payload.hasPrefix("node:") {
            let parts = payload.split(separator: ":")
            guard parts.count == 3, let srcRule = Int(parts[1]), let srcNode = Int(parts[2]),
                  draft.rules.indices.contains(srcRule), draft.rules[srcRule].nodes.indices.contains(srcNode) else { return false }
            let moved = draft.rules[srcRule].nodes.remove(at: srcNode)
            var dest = min(targetNodeIdx, draft.rules[targetRuleIdx].nodes.count)
            if srcRule == targetRuleIdx && srcNode < dest { dest = max(0, dest - 1) }
            draft.rules[targetRuleIdx].nodes.insert(moved, at: dest)
            return true
        }
        return false
    }

    private func saveAndUse() async {
        saving = true
        errorMessage = ""
        defer { saving = false }
        do {
            let saved = try await model.saveRoute(draft)
            model.launchScope = .workbench
            await model.selectProfile(saved.asVirtualProfile)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct FlowChipsView<Content: View>: View {
    let items: [String]
    let content: (String) -> Content

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(items, id: \.self) { item in
                    content(item)
                }
            }
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
