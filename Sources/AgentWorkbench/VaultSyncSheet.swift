import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct VaultSyncSheet: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.workbenchPalette) private var palette

    private enum ConnectMode: String, CaseIterable, Identifiable {
        case github, pairing, webdav
        var id: String { rawValue }
        var title: String {
            switch self {
            case .github: "GitHub 登录（推荐）"
            case .pairing: "粘贴同步码"
            case .webdav: "WebDAV / 自建"
            }
        }
    }

    @State private var mode: ConnectMode = .github
    @State private var ghToken = ""
    @State private var passphrase = ""
    @State private var confirmPassphrase = ""

    @State private var davUrl = ""
    @State private var davUser = ""
    @State private var davPassword = ""
    @State private var allowLan = false

    @State private var pairingInput = ""
    @State private var pairingPassphrase = ""

    @State private var includePassInPairing = true
    @State private var pairingCode = ""
    @State private var pairingQR: CGImage?
    @State private var copiedPairing = false

    @State private var showOfflineBackup = false
    @State private var backupPassphrase = ""

    @State private var busy = false
    @State private var errorMessage = ""
    @State private var feedbackMessage = ""
    @State private var confirmOverwriteAction: VaultSyncDirection?

    private static let githubTokenURL = URL(
        string: "https://github.com/settings/tokens/new?description=Agent%20Workbench%20Sync&scopes=gist"
    )!

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "icloud.and.arrow.up.and.down")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(palette.color("accent"))
                VStack(alignment: .leading, spacing: 2) {
                    Text("多端加密同步").font(.headline)
                    Text("跨 macOS / Windows / Android 同步 API 配置、Key 与积木路由。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
                    .disabled(busy)
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if model.vaultSyncStatus.connected {
                        connectedBody
                    } else {
                        disconnectedBody
                    }

                    DisclosureGroup("离线加密备份导出 / 导入（.awbvault）", isExpanded: $showOfflineBackup) {
                        offlineBackupSection
                            .padding(.top, 8)
                    }
                    .font(.callout)
                }
                .padding(.vertical, 2)
            }

            if !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(palette.color("red"))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !feedbackMessage.isEmpty {
                Text(feedbackMessage)
                    .font(.caption)
                    .foregroundStyle(palette.color("green"))
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 6) {
                Image(systemName: "lock.shield").foregroundStyle(palette.color("green"))
                Text("PBKDF2 (600k) + AES-256-GCM 本地端到端加密。口令以 0600 权限仅留本机永不上传，远端仅存密文；不同步聊天记录与本地路径。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(width: 560, height: 600)
        .confirmationDialog(
            confirmOverwriteAction == .pull ? "确认拉取覆盖本机？" : "确认推送覆盖远端？",
            isPresented: Binding(
                get: { confirmOverwriteAction != nil },
                set: { if !$0 { confirmOverwriteAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let action = confirmOverwriteAction {
                Button(action == .pull ? "拉取覆盖本机" : "推送覆盖远端", role: .destructive) {
                    confirmOverwriteAction = nil
                    runSync(action)
                }
            }
            Button("取消", role: .cancel) { confirmOverwriteAction = nil }
        } message: {
            Text(confirmOverwriteAction == .pull
                ? "远端保险库将替换本机所有调用配置与路由方案（历史对话不受影响）。"
                : "本机当前调用配置与路由方案将直接覆盖远端加密保险库。")
        }
    }

    private var connectedBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Circle().fill(palette.color("green")).frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.vaultSyncStatus.provider == "github_gist"
                        ? "@\(model.vaultSyncStatus.githubLogin) · GitHub 私有 Gist"
                        : "WebDAV · \(model.vaultSyncStatus.webdavUrl)")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text("本机 \(model.profiles.filter { $0.id != "free" }.count) 个调用配置 · \(model.routes.count) 个路由方案"
                        + (model.vaultSyncStatus.lastSyncedAt > 0
                            ? " · 上次同步 \(Date(timeIntervalSince1970: TimeInterval(model.vaultSyncStatus.lastSyncedAt)).formatted(date: .abbreviated, time: .shortened))"
                            : ""))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("退出登录") {
                    model.disconnectVaultSync()
                    pairingCode = ""
                    pairingQR = nil
                    feedbackMessage = "已退出多端同步（本机配置与 Key 完整保留）。"
                    errorMessage = ""
                }
                .disabled(busy)
            }
            .padding(12)
            .background(palette.color("mantle"), in: RoundedRectangle(cornerRadius: 10))

            if !model.vaultSyncStatus.lastSyncSummary.isEmpty {
                Text(model.vaultSyncStatus.lastSyncSummary)
                    .font(.caption).foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Button {
                    runSync(.merge)
                } label: {
                    Label(busy ? "正在同步…" : "立即同步（智能合并）", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy)

                Button("推送覆盖远端") { confirmOverwriteAction = .push }
                    .disabled(busy)
                Button("拉取覆盖本机") { confirmOverwriteAction = .pull }
                    .disabled(busy)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("同步到其他设备（Mac / Windows / Android）", systemImage: "qrcode")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Button(pairingCode.isEmpty ? "生成二维码" : "刷新同步码") {
                        generatePairing()
                    }
                    .disabled(busy)
                }
                Toggle("同步码中包含加密口令（另一台设备扫码即用，请勿截图分享）", isOn: $includePassInPairing)
                    .font(.caption)
                    .onChange(of: includePassInPairing) { _, _ in
                        pairingCode = ""
                        pairingQR = nil
                    }

                if !pairingCode.isEmpty {
                    HStack(alignment: .top, spacing: 14) {
                        if let qr = pairingQR {
                            let width = min(190, SSHConnectionCode.displayWidth(qr))
                            Image(decorative: qr, scale: 1)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: width, height: width)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            Text("在 Android「调用配置 → 多端同步」直接扫码，或在 Windows / Mac 粘贴以下同步码：")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(pairingCode)
                                .font(.system(size: 10, design: .monospaced))
                                .textSelection(.enabled)
                                .lineLimit(5)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(palette.color("base"), in: RoundedRectangle(cornerRadius: 6))
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(pairingCode, forType: .string)
                                copiedPairing = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { copiedPairing = false }
                            } label: {
                                Label(copiedPairing ? "已复制同步码" : "复制同步码", systemImage: copiedPairing ? "checkmark" : "doc.on.doc")
                            }
                        }
                    }
                    .padding(.top, 4)
                }
            }
            .padding(12)
            .background(palette.color("mantle"), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private var disconnectedBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("同步方式", selection: $mode) {
                ForEach(ConnectMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if mode == .github {
                HStack(spacing: 8) {
                    Button {
                        NSWorkspace.shared.open(Self.githubTokenURL)
                    } label: {
                        Label("一键打开 GitHub 创建 gist Token", systemImage: "safari")
                    }
                    Button {
                        errorMessage = ""
                        if let token = VaultTransport.readLocalGhToken() {
                            ghToken = token
                            feedbackMessage = "已从本机 gh CLI 读取登录 Token。"
                        } else {
                            errorMessage = "未检测到已登录的本机 gh CLI，请点击左侧链接生成仅含 gist 权限的 Token。"
                        }
                    } label: {
                        Label("从本机 gh 读取", systemImage: "terminal")
                    }
                }
                LabeledField("GitHub Token（仅需 gist 权限）") {
                    SecureField("ghp_... 或 github_pat_...", text: $ghToken)
                }
                LabeledField("端到端同步口令（用于本机加密 API Key，至少 6 位）") {
                    SecureField("请记住此口令，其他设备需使用同一口令解密", text: $passphrase)
                }
                LabeledField("确认口令（可选，首次创建建议复核）") {
                    SecureField("再次输入以防输错", text: $confirmPassphrase)
                }
                HStack {
                    Spacer()
                    Button(busy ? "正在登录并同步…" : "登录并同步") {
                        connectGitHub()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || ghToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || passphrase.trimmingCharacters(in: .whitespacesAndNewlines).count < 6)
                }
            } else if mode == .pairing {
                LabeledField("粘贴来自 Mac / Windows / Android 的同步码") {
                    TextEditor(text: $pairingInput)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(height: 76)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                }
                LabeledField("端到端同步口令（若同步码已包含口令可留空）") {
                    SecureField("可留空", text: $pairingPassphrase)
                }
                HStack {
                    Spacer()
                    Button(busy ? "正在接入…" : "接入并同步") {
                        applyPairing()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || pairingInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else {
                LabeledField("WebDAV / HTTPS 单文件地址") {
                    TextField("https://nas.example.com/dav/agent-workbench-vault.json", text: $davUrl)
                }
                HStack(spacing: 10) {
                    LabeledField("用户名（可选，留空用 Bearer）") {
                        TextField("可留空", text: $davUser)
                    }
                    LabeledField("密码 / Bearer Token（可选）") {
                        SecureField("可留空", text: $davPassword)
                    }
                }
                Toggle("允许可信局域网 HTTP（数据仍经 AES-256-GCM 端到端加密）", isOn: $allowLan)
                    .font(.caption)
                LabeledField("端到端同步口令（至少 6 位）") {
                    SecureField("至少 6 位", text: $passphrase)
                }
                HStack {
                    Spacer()
                    Button(busy ? "正在连接并同步…" : "连接并同步") {
                        connectWebDav()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || davUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || passphrase.trimmingCharacters(in: .whitespacesAndNewlines).count < 6)
                }
            }
        }
        .textFieldStyle(.roundedBorder)
    }

    private var offlineBackupSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledField("备份口令（至少 6 位）") {
                SecureField("用于加密导出或解密导入", text: $backupPassphrase)
            }
            HStack(spacing: 8) {
                Button("导出 .awbvault 加密文件") { exportBackupFile() }
                    .disabled(busy || backupPassphrase.trimmingCharacters(in: .whitespacesAndNewlines).count < 6)
                Button("导入并合并 .awbvault") { importBackupFile(direction: .merge) }
                    .disabled(busy || backupPassphrase.trimmingCharacters(in: .whitespacesAndNewlines).count < 6)
                Button("导入并覆盖本机") { importBackupFile(direction: .pull) }
                    .disabled(busy || backupPassphrase.trimmingCharacters(in: .whitespacesAndNewlines).count < 6)
            }
        }
        .textFieldStyle(.roundedBorder)
    }

    private func connectGitHub() {
        errorMessage = ""
        feedbackMessage = ""
        if !confirmPassphrase.isEmpty && passphrase != confirmPassphrase {
            errorMessage = "两次输入的同步口令不一致"
            return
        }
        busy = true
        Task {
            defer { busy = false }
            do {
                let msg = try await model.connectVaultSyncGitHub(token: ghToken, passphrase: passphrase)
                ghToken = ""
                passphrase = ""
                confirmPassphrase = ""
                feedbackMessage = msg
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func connectWebDav() {
        errorMessage = ""
        feedbackMessage = ""
        busy = true
        Task {
            defer { busy = false }
            do {
                let msg = try await model.connectVaultSyncWebDav(
                    url: davUrl,
                    username: davUser,
                    password: davPassword,
                    passphrase: passphrase,
                    allowInsecureLan: allowLan
                )
                davPassword = ""
                passphrase = ""
                feedbackMessage = msg
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func applyPairing() {
        errorMessage = ""
        feedbackMessage = ""
        busy = true
        Task {
            defer { busy = false }
            do {
                let msg = try await model.applyVaultPairingCode(pairingInput, passphrase: pairingPassphrase)
                pairingInput = ""
                pairingPassphrase = ""
                feedbackMessage = msg
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func runSync(_ direction: VaultSyncDirection) {
        errorMessage = ""
        feedbackMessage = ""
        busy = true
        Task {
            defer { busy = false }
            do {
                feedbackMessage = try await model.runVaultSync(direction: direction)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func generatePairing() {
        errorMessage = ""
        do {
            let code = try model.makeVaultPairingCode(includePassphrase: includePassInPairing)
            pairingCode = code
            pairingQR = SSHConnectionCode.qrImage(code)
            copiedPairing = false
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func exportBackupFile() {
        errorMessage = ""
        feedbackMessage = ""
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "agent-workbench-vault.awbvault"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let json = try await model.exportEncryptedVault(passphrase: backupPassphrase)
                try Data(json.utf8).write(to: dest, options: .atomic)
                feedbackMessage = "已导出加密备份：\(dest.lastPathComponent)"
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func importBackupFile(direction: VaultSyncDirection) {
        errorMessage = ""
        feedbackMessage = ""
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let src = panel.url else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let text = try String(contentsOf: src, encoding: .utf8)
                feedbackMessage = try await model.importEncryptedVault(envelopeJSON: text, passphrase: backupPassphrase, direction: direction)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

private struct LabeledField<Content: View>: View {
    let label: String
    @ViewBuilder let content: () -> Content

    init(_ label: String, @ViewBuilder content: @escaping () -> Content) {
        self.label = label
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            content()
        }
    }
}
