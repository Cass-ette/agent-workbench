import SwiftUI

struct SwitchApiForkSheet: View {
    @ObservedObject var model: ManagerModel
    let source: LocalHistoryEntry
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workbenchPalette) private var palette

    @State private var selectedProfileID: String
    @State private var targetModels: [String] = []
    @State private var selectedModel = ""
    @State private var searchQuery = ""
    @State private var agyProtocol: String
    @State private var isLoading = false
    @State private var loadError = ""

    init(model: ManagerModel, source: LocalHistoryEntry) {
        self.model = model
        self.source = source
        let initial = model.profiles.first { $0.id != source.profile_id } ?? model.profiles.first
        _selectedProfileID = State(initialValue: initial?.id ?? "")
        _agyProtocol = State(initialValue: initial.flatMap { model.agyProtocol(for: $0.id) } ?? source.agy_protocol ?? "openai")
    }

    private var selectedProfile: KeyProfile? {
        model.profiles.first { $0.id == selectedProfileID }
    }

    private var targetGateway: String {
        selectedProfile?.gateway ?? model.defaultGateway
    }

    private var filteredModels: [String] {
        let term = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return targetModels }
        return targetModels.filter { $0.localizedCaseInsensitiveContains(term) }
    }

    private var canSubmit: Bool {
        selectedProfile != nil && !selectedModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func loadModels(for profileID: String) async {
        guard !profileID.isEmpty else { targetModels = []; selectedModel = ""; return }
        isLoading = true
        loadError = ""
        agyProtocol = model.agyProtocol(for: profileID) ?? source.agy_protocol ?? "openai"
        do {
            let list = try await model.loadModelsForFork(profileID: profileID)
            guard selectedProfileID == profileID else { return }
            targetModels = list
            if selectedModel.isEmpty || !list.contains(selectedModel) {
                selectedModel = list.first ?? selectedModel
            }
        } catch {
            guard selectedProfileID == profileID else { return }
            targetModels = []
            loadError = error.localizedDescription
        }
        isLoading = false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("换 API 继续 · 注入上下文").font(.headline)
                    Text("将当前对话上下文分支到目标调用配置，原对话与原配置完整保留")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("来源上下文").font(.caption2).foregroundStyle(.secondary)
                    Text(source.title.isEmpty ? "未命名对话" : source.title).font(.callout.weight(.semibold)).lineLimit(1)
                }
                Text("\(source.clientKind.title) · \(source.isGlobal ? "系统 CLI" : (source.profile_name.isEmpty ? "未知配置" : source.profile_name)) · \(source.model.isEmpty ? "默认模型" : source.model)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Text(source.workspace)
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.middle)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.color("mantle"), in: RoundedRectangle(cornerRadius: 10))

            if model.profiles.isEmpty {
                Text("还没有可用的工作台调用配置，请先在左侧添加调用配置。")
                    .font(.callout).foregroundStyle(palette.color("red"))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("目标调用配置").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 8)], spacing: 8) {
                            ForEach(model.profiles) { profile in
                                let chosen = profile.id == selectedProfileID
                                let sameSource = profile.id == source.profile_id && !source.isGlobal
                                Button {
                                    selectedProfileID = profile.id
                                    selectedModel = ""
                                    searchQuery = ""
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: chosen ? "checkmark.circle.fill" : "key.horizontal")
                                            .foregroundStyle(chosen ? palette.color("accent") : palette.color("muted"))
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(profile.name + (sameSource ? "（原配置）" : ""))
                                                .font(.callout.weight(.medium)).lineLimit(1)
                                            Text(URL(string: profile.gateway ?? model.defaultGateway)?.host ?? (profile.gateway ?? model.defaultGateway))
                                                .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(8)
                                    .background(chosen ? palette.color("accent").opacity(0.12) : palette.color("mantle"),
                                                in: RoundedRectangle(cornerRadius: 8))
                                    .overlay(RoundedRectangle(cornerRadius: 8)
                                        .stroke(chosen ? palette.color("accent") : palette.color("surface1"), lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }.frame(maxHeight: 140)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("目标模型").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Spacer()
                        if !targetModels.isEmpty {
                            Text("\(targetModels.count) 个可用").font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                        }
                        Button {
                            Task { await loadModels(for: selectedProfileID) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .disabled(isLoading || selectedProfileID.isEmpty)
                    }
                    HStack(spacing: 8) {
                        TextField("搜索模型", text: $searchQuery)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 160)
                        Picker("目标模型", selection: $selectedModel) {
                            if isLoading {
                                Text("正在读取模型…").tag("")
                            } else if filteredModels.isEmpty {
                                Text(targetModels.isEmpty ? "可下方手填模型 ID" : "无匹配模型").tag("")
                            }
                            if !selectedModel.isEmpty && !filteredModels.contains(selectedModel) {
                                Text(selectedModel).tag(selectedModel)
                            }
                            ForEach(filteredModels, id: \.self) { item in
                                Text(item).tag(item)
                            }
                        }
                        .labelsHidden()
                        .disabled(isLoading || filteredModels.isEmpty)
                    }
                    TextField("模型 ID（可手动填写）", text: $selectedModel)
                        .textFieldStyle(.roundedBorder)
                    if !loadError.isEmpty {
                        Text("模型列表读取失败：\(loadError)").font(.caption).foregroundStyle(palette.color("red"))
                    }
                }

                if source.clientKind == .agy {
                    Picker("Antigravity 调用协议", selection: $agyProtocol) {
                        Text("OpenAI Chat Completions").tag("openai")
                        Text("Gemini GenerateContent").tag("genai")
                    }
                    .pickerStyle(.segmented)
                }

                if let profile = selectedProfile {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "arrow.triangle.branch").foregroundStyle(palette.color("accent"))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("目标网关确认：\(profile.name) · \(selectedModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未选模型" : selectedModel)")
                                .font(.callout.weight(.medium))
                            Text("历史上下文将发往 \(targetGateway)，原对话完整保留。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.color("accent").opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                }
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("确认注入并启动分支") {
                    guard let profile = selectedProfile else { return }
                    let targetModel = selectedModel.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !targetModel.isEmpty else { return }
                    model.launchFork(from: source, profile: profile, model: targetModel,
                                     agyProtocol: source.clientKind == .agy ? agyProtocol : nil)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
            }
        }
        .padding(20)
        .frame(width: 520)
        .task(id: selectedProfileID) {
            await loadModels(for: selectedProfileID)
        }
    }
}
