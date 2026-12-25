import AppKit
import Darwin
import SwiftUI

// The helper is bound to this app instance by private pipes. It needs neither
// the SSH rendezvous token nor a listening socket, and exits on stdin EOF.
@MainActor
final class RemoteControl: ObservableObject {
    struct Status: Decodable {
        struct Phone: Codable {
            struct Request: Codable { let id, nonce: String }
            struct Receipt: Codable { let nonce, action: String }
            let origin, hostId: String
            let enrolled, candidate: String?
            let requests: [Request]
            let last: Receipt?
        }
        let phone: Phone?
        struct Device: Decodable, Identifiable { let id: String; let mode: String }
        let origin, hostId, qr: String
        let online, temporary: Bool
        let pending: [String]
        let devices: [Device]
    }
    @Published private(set) var status: Status?
    @Published private(set) var running = false
    @Published private(set) var error = ""
    private var process: Process?
    private var input: FileHandle?
    private let writes = DispatchQueue(label: "workbench.relay.input")
    private var controllers = Set<String>()
    private weak var model: ManagerModel?

    func start(_ model: ManagerModel) {
        guard !running, let root = Bundle.main.resourceURL?.appendingPathComponent("relay") else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard FileManager.default.fileExists(atPath: home.appendingPathComponent(".agent-workbench/host.json").path) else {
            error = "缺少 ~/.agent-workbench/host.json。请先按说明配置个人中继。"
            return
        }
        let child = Process(), incoming = Pipe(), outgoing = Pipe()
        child.executableURL = root.appendingPathComponent("node")
        child.arguments = [root.appendingPathComponent("host.js").path, "--managed"]
        child.currentDirectoryURL = root
        child.environment = ["HOME": home.path]
        guard fcntl(outgoing.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            error = "无法准备接续程序输入。"
            return
        }
        child.standardInput = outgoing
        child.standardOutput = incoming
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch {
            self.error = "无法启动接续程序，请使用完整桌面安装包。"
            return
        }
        self.model = model
        process = child
        input = outgoing.fileHandleForWriting
        running = true
        error = ""
        let reader = incoming.fileHandleForReading
        Task.detached { [weak self] in
            var buffer = Data()
            while true {
                let bytes = reader.availableData
                if bytes.isEmpty { break }
                buffer.append(bytes)
                if buffer.count > 1_048_576 { break }
                while let end = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[..<end])
                    buffer.removeSubrange(...end)
                    await self?.receive(line, from: child)
                }
            }
            await self?.ended(child)
        }
    }

    private func ended(_ child: Process) {
        guard process === child else { return }
        stop()
        error = "接续程序已退出，请检查 host.json 与中继配置。"
    }

    func stop() {
        if let input { writes.async { try? input.close() } }
        if let process, process.isRunning { process.terminate() }
        process = nil
        input = nil
        running = false
        status = nil
        for session in model?.terminalSessions ?? [] {
            for client in controllers {
                session.control.replay.release(client)
                session.chat?.lease.release(client)
            }
        }
        controllers.removeAll()
    }

    func send(_ line: String) {
        guard let input else { return }
        let bytes = Data((line + "\n").utf8)
        writes.async { try? input.write(contentsOf: bytes) }
    }

    func forwardPhoneRequest(_ request: [String: Any]) throws {
        guard let phone = status?.phone, running, input != nil,
              let action = request["action"] as? String, ["enroll", "view", "control", "deny"].contains(action),
              request["hostId"] as? String == phone.hostId, request["origin"] as? String == phone.origin else {
            throw RemoteWorkbenchError.invalid("请重新连接并核对验证器状态。")
        }
        let fields = request.filter { ["action", "hostId", "origin", "key", "nonce", "signature", "id"].contains($0.key) }
        let data = try JSONSerialization.data(withJSONObject: ["phoneRequest": fields])
        guard data.count <= 2048 else { throw RemoteWorkbenchError.invalid("验证请求过大。") }
        send(String(decoding: data, as: UTF8.self))
    }

    private func receive(_ line: Data, from child: Process) async {
        guard process === child, let model,
              let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        if let update = message["state"], let data = try? JSONSerialization.data(withJSONObject: update) {
            status = try? JSONDecoder().decode(Status.self, from: data)
            return
        }
        guard let number = message["rpc"] as? Int, let payload = message["payload"] as? [String: Any],
              let op = payload["op"] as? String, let client = payload["client_id"] as? String,
              ["state", "attach", "detach", "output", "input", "chat"].contains(op),
              let request = try? JSONSerialization.data(withJSONObject: payload) else { return }
        let reply = await model.handleRemoteRequest(request, relay: true)
        guard process === child else { return }
        if let result = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
           result["ok"] as? Bool == true {
            if op == "attach" || payload["action"] as? String == "claim" { controllers.insert(client) }
            if op == "detach" || payload["action"] as? String == "release" { controllers.remove(client) }
        }
        send("{\"rpc\":\(number),\"response\":\(String(decoding: reply, as: UTF8.self))}")
    }
}

struct RemoteControlPanel: View {
    let model: ManagerModel
    @ObservedObject var control: RemoteControl
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("开启 Remote Control", isOn: Binding(get: { control.running }, set: {
                if $0 { control.start(model) } else { control.stop() }
            })).toggleStyle(.switch)
            Text("手机浏览器跨网接续，无需开启 SSH。保持电脑唤醒、工作台运行。退出工作台后自动关闭。")
                .foregroundStyle(.secondary)
            if !control.error.isEmpty { Text(control.error).foregroundStyle(.red) }
            if let state = control.status {
                Label(state.online ? "已连接 · \(state.origin)" : "正在重连 · 请检查中继和网络", systemImage: state.online ? "lock.shield" : "wifi.exclamationmark")
                if let phone = state.phone {
                    if let id = phone.enrolled {
                        HStack {
                            Text("手机验证器").font(.callout)
                            Text(id).monospaced()
                            Spacer()
                            Button("解除绑定", role: .destructive) { control.send("phone-remove \(id)") }
                        }
                    } else if let id = phone.candidate {
                        Text("请与本人手机核对以下指纹。绑定后，该手机可以批准新浏览器查看或接管任务。")
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Text(id).monospaced()
                            Spacer()
                            Button("拒绝") { control.send("phone-reject \(id)") }
                            Button("绑定验证器") { control.send("phone-accept \(id)") }
                        }
                    } else {
                        Text("可选：Android 通过 SSH 连接本机后，在「手机验证器」申请绑定。").font(.caption)
                    }
                }
                if state.online {
                    HStack(spacing: 15) {
                        if let bytes = Data(base64Encoded: state.qr), let image = NSImage(data: bytes) {
                            Image(nsImage: image).interpolation(.none).resizable().frame(width: 180, height: 180)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            Text("用手机相机扫码，在系统浏览器打开。")
                            Text(state.temporary ? "二维码单次有效，2 分钟后过期。请勿分享。" : "请在手机完成通行密钥或单点登录。")
                                .font(.caption).foregroundStyle(.secondary)
                            if state.temporary { Button("刷新二维码") { control.send("invite") } }
                            Text("电脑指纹").font(.caption)
                            Text(state.hostId).monospaced()
                        }
                    }
                }
                if !state.pending.isEmpty || !state.devices.isEmpty {
                    Divider()
                    Text("核对手机上的两个指纹。一致后再授权，允许接管可操作终端和审批。")
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(state.pending, id: \.self) { id in
                                HStack {
                                    Text(id).monospaced(); Spacer()
                                    Button("只读") { control.send("view \(id)") }
                                    Button("允许接管") { control.send("control \(id)") }
                                    Button("拒绝") { control.send("revoke \(id)") }
                                }
                            }
                            ForEach(state.devices) { device in
                                HStack {
                                    Text(device.id).monospaced(); Spacer()
                                    Text(device.mode == "view" ? "只读" : "允许接管")
                                    Button("撤销") { control.send("revoke \(device.id)") }
                                }
                            }
                        }
                    }.frame(height: min(115, CGFloat(state.pending.count + state.devices.count) * 36))
                }
            }
            Link("配置个人中继", destination: URL(string: "https://github.com/Cass-ette/agent-workbench/tree/main/relay")!)
        }
    }
}
