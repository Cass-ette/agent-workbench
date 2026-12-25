import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

struct SSHConnectionCode: Encodable {
    private static let pixelsPerModule = 6
    let name: String
    let host: String
    let user: String
    let port: Int
    let host_key: String
    let platform = "macos"
    let remember = true
    var route: String?

    func payload() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let prefix = route == nil ? "workbench-ssh-v1:" : "workbench-jump-v1:"
        return prefix + (try encoder.encode(self)).base64EncodedString()
    }

    static func qrImage(_ payload: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let pattern = filter.outputImage else { return nil }
        // Retain a white quiet zone in both themes and use whole pixels per module.
        let white = CIImage(color: .white).cropped(to: pattern.extent.insetBy(dx: -4, dy: -4))
        let scale = CGFloat(pixelsPerModule)
        let image = pattern.composited(over: white).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return CIContext(options: [.useSoftwareRenderer: true]).createCGImage(image, from: image.extent)
    }

    static func displayWidth(_ image: CGImage) -> CGFloat {
        let modules = image.width / pixelsPerModule
        return CGFloat(modules * min(3, max(2, 280 / modules)))
    }
}

struct SSHLaunchSheet: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("在 SSH 服务器运行").font(.headline)
            TextField("系统 SSH 别名，如 lab", text: $model.sshAlias)
            TextField("远端项目目录，如 ~/projects/demo", text: $model.sshProject)
            Picker("远端客户端", selection: $model.sshClient) {
                ForEach(ClientKind.allCases) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented)
            Text("使用服务器已安装的 CLI、账号和权限，不传本机调用 Key。每次启动新进程，不会恢复旧终端。断开 SSH 可能结束远端任务。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("连接并启动") { model.launchSSH() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.installingApplicationUpdate ||
                              SSHHost.launch(model.sshAlias, project: model.sshProject, client: model.sshClient) == nil)
            }
        }.textFieldStyle(.roundedBorder).padding(20).frame(width: 450)
    }
}

struct SSHConnectionSheet: View {
    @ObservedObject var model: ManagerModel
    @ObservedObject private var bridge: SSHBridge
    @Environment(\.dismiss) private var dismiss
    @State private var addresses: [String] = []
    @State private var host = ""
    @State private var port = String(UserDefaults.standard.object(forKey: "remote.ssh.port") as? Int ?? 22)
    @State private var status = ""
    @State private var pairing: (payload: String, fingerprint: String, image: CGImage?)?
    private enum Mode { case relay, lan, bridge }
    @State private var mode: Mode
    @AppStorage("ssh.jumpHost") private var jumpHost = ""
    private let user = NSUserName()

    init(model: ManagerModel) {
        self.model = model
        self.bridge = model.sshBridge
        _mode = State(initialValue: model.sshBridge.running ? .bridge : model.remoteControl.running ? .relay : .lan)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("手机连接这台电脑").font(.headline)
            Picker("连接方式", selection: $mode) {
                Text("局域网 SSH").tag(Mode.lan)
                Text("SSH 中转").tag(Mode.bridge)
                Text("浏览器 Remote Control").tag(Mode.relay)
            }.pickerStyle(.segmented).labelsHidden()
            if mode == .relay {
                RemoteControlPanel(model: model, control: model.remoteControl)
            } else if mode == .bridge {
                Text("手机经可信 SSH 服务器接回这台 Mac。任务、工作目录和 Key 仍在 Mac，不需要域名。")
                TextField("本机 SSH 主机别名，如 s 或 lab", text: $jumpHost).disabled(bridge.running)
                Toggle("允许通过 SSH 接续这台电脑的工作台", isOn: Binding(get: { model.remoteEnabled }, set: { model.setRemoteEnabled($0) }))
                Text("Mac 需开启远程登录（22 端口）。中转服务器需支持 Unix 套接字转发和 nc -U。先在系统终端验证 SSH 免交互登录。该服务器账号可连接 Mac 的 SSH 登录入口，仍须验证 Mac 身份并登录。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if bridge.running {
                    Button("停止中转", role: .destructive) { bridge.stop(); status = "" }
                } else {
                    Button("启动 SSH 中转") { bridge.start(jumpHost) }
                        .disabled(!model.remoteEnabled || !SSHHost.valid(jumpHost))
                }
                Text(bridge.message).font(.callout)
            } else {
                sshFields
            }
            if mode != .relay, model.remoteEnabled, let pairing {
                HStack(spacing: 16) {
                    if let image = pairing.image {
                        let width = SSHConnectionCode.displayWidth(image)
                        Image(decorative: image, scale: 1).interpolation(.none).resizable()
                            .frame(width: width, height: width).accessibilityLabel("SSH 配对二维码")
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("用 Android 工作台扫码").font(.headline)
                        Text("运行环境 → 扫码连接").font(.callout)
                        Text("电脑指纹").foregroundStyle(.secondary)
                        Text(pairing.fingerprint).font(.system(.body, design: .monospaced))
                        Text("核对后在手机上登录 SSH，无需 HTTPS。请勿分享连接码。")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if !status.isEmpty { Text(status).font(.caption) }
            HStack {
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                if mode != .relay {
                    Button("复制连接码", action: copyCode).disabled(pairing == nil)
                }
            }
        }
        .padding(20)
        .frame(width: mode == .relay ? 500 : 560)
        .onChange(of: mode, initial: true) { _, _ in updatePairing() }
        .onChange(of: host) { _, _ in updatePairing() }
        .onChange(of: port) { _, _ in updatePairing() }
        .onChange(of: bridge.route) { _, _ in updatePairing() }
        .onChange(of: model.remoteEnabled) { _, _ in updatePairing() }
        .task(id: model.remoteEnabled ? pairing?.payload : nil) {
            guard mode == .lan, model.remoteEnabled, pairing != nil, let value = Int(port),
                  value != UserDefaults.standard.integer(forKey: "remote.ssh.port") else { return }
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            model.refreshRemoteDiscovery(port: value)
        }
    }

    private var sshFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("先在系统设置的「通用 → 共享」开启远程登录，并允许此账号连接。")
                .foregroundStyle(.secondary)
            if !addresses.isEmpty {
                Picker("本机地址", selection: $host) {
                    if !addresses.contains(host) { Text("自定义").tag(host) }
                    ForEach(addresses, id: \.self) { Text($0).tag($0) }
                }
            }
            TextField("局域网地址", text: $host)
            TextField("SSH 端口", text: $port)
            Text("登录账号 \(user)。请填写手机与电脑所在局域网的地址。")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("允许通过 SSH 接续这台电脑的工作台", isOn: Binding(get: { model.remoteEnabled }, set: { model.setRemoteEnabled($0) }))
            if !model.remoteDiscoveryMessage.isEmpty {
                Text(model.remoteDiscoveryMessage).font(.caption).foregroundStyle(.secondary)
            }
            Text("局域网模式下手机和电脑需在同一网络。保持电脑和工作台运行，断开手机不结束任务。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task {
            addresses = await Task.detached {
                let task = Process()
                let pipe = Pipe()
                task.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
                task.standardOutput = pipe
                guard (try? task.run()) != nil else { return [String]() }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
                return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
                    let fields = line.split(whereSeparator: \.isWhitespace)
                    guard fields.count > 1, fields[0] == "inet", !fields[1].hasPrefix("127."),
                          !fields[1].hasPrefix("169.254.") else { return nil }
                    return String(fields[1])
                }
            }.value
            if host.isEmpty { host = addresses.first ?? "" }
        }
    }

    private func updatePairing() {
        status = ""
        pairing = nil
        guard mode != .relay else { return }
        let viaSSH = mode == .bridge
        guard !viaSSH || bridge.route != nil else { return }
        let address = viaSSH ? "127.0.0.1" : host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address.range(of: #"^(?:[A-Za-z0-9][A-Za-z0-9._-]{0,252}|[0-9a-fA-F:]*:[0-9a-fA-F:]+)$"#,
                            options: .regularExpression) != nil,
              let port = Int(viaSSH ? "22" : port), (1...65535).contains(port) else {
            status = "请填写有效的地址和端口。"
            return
        }
        let key = (try? String(contentsOfFile: "/etc/ssh/ssh_host_ed25519_key.pub", encoding: .utf8))?
            .split(whereSeparator: \.isWhitespace).prefix(2).joined(separator: " ") ?? ""
        guard key.range(of: #"^ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43}$"#, options: .regularExpression) != nil,
              let fingerprint = RemoteDiscoveryIdentity.fingerprint(key) else {
            status = "读不到电脑的 SSH 主机密钥。请先开启远程登录。"
            return
        }
        let code = SSHConnectionCode(name: Host.current().localizedName ?? "Mac", host: address,
                                     user: user, port: port, host_key: key,
                                     route: viaSSH ? bridge.route?.uuidString.lowercased() : nil)
        guard let payload = try? code.payload(), payload.utf8.count <= 2048 else {
            status = "连接信息过长，无法生成配对码。"
            return
        }
        let image = model.remoteEnabled ? SSHConnectionCode.qrImage(payload) : nil
        pairing = (payload, String(fingerprint.prefix(16)), image)
        if model.remoteEnabled && image == nil { status = "二维码生成失败，仍可复制连接码。" }
    }

    private func copyCode() {
        guard let pairing else { return }
        if mode == .lan, let value = Int(port) { model.refreshRemoteDiscovery(port: value) }
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(pairing.payload, forType: .string) else {
            status = "无法写入剪贴板。"
            return
        }
        status = "已复制。到手机工作台的「运行环境 → 添加电脑」粘贴。"
    }
}
