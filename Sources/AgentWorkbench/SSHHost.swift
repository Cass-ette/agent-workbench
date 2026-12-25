import Combine
import Foundation

enum SSHHost {
    static func valid(_ alias: String) -> Bool {
        alias.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._-]{0,252}\z"#, options: .regularExpression) != nil
    }

    static let options = ["-a", "-x", "-S", "none", "-o", "ControlMaster=no",
                          "-o", "ServerAliveInterval=20", "-o", "ServerAliveCountMax=3",
                          "-o", "ConnectTimeout=12", "-o", "PermitLocalCommand=no"]

    static func launch(_ alias: String, project: String, client: ClientKind) -> TerminalLaunchSpec? {
        guard valid(alias), !project.isEmpty, project.utf8.count <= 1024,
              project.rangeOfCharacter(from: .controlCharacters) == nil,
              project == "~" || project.hasPrefix("~/") || project.hasPrefix("/") else { return nil }
        let path = project == "~" ? "." : project.hasPrefix("~/") ? "." + project.dropFirst() : project
        let command = "cd '" + path.replacingOccurrences(of: "'", with: "'\\''") + "' && exec " + client.rawValue
        return TerminalLaunchSpec(executable: "/usr/bin/ssh",
            arguments: options + ["-tt", "-o", "ClearAllForwardings=yes", "-o", "StrictHostKeyChecking=ask", "--", alias, command],
            workspace: NSHomeDirectory(), environment: environment.map { "\($0.key)=\($0.value)" } +
                ["TERM=xterm-256color", "COLORTERM=truecolor"])
    }

    static var environment: [String: String] {
        let allow = ["HOME", "PATH", "USER", "LOGNAME", "LANG", "LC_CTYPE", "SSH_AUTH_SOCK", "TMPDIR"]
        return ProcessInfo.processInfo.environment.filter { allow.contains($0.key) }
    }

    // A per-run Unix socket on the SSH server, never a TCP listener. Only
    // forward to the computer's SSH server, not the workbench RPC service.
    static func bridgeArguments(_ alias: String, route: UUID) -> [String]? {
        guard valid(alias) else { return nil }
        let socket = "/tmp/awb-\(route.uuidString.lowercased()).sock"
        let script = "test -S \(socket) && test ! -L \(socket) && chmod 600 \(socket) && " +
            "command -v nc >/dev/null && echo AWB_READY && cat >/dev/null; " +
            "test -S \(socket) && unlink \(socket)"
        return options + ["-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                          "-o", "ExitOnForwardFailure=yes", "-o", "ForkAfterAuthentication=no",
                          "-R", "\(socket):127.0.0.1:22", "--", alias, script]
    }
}

@MainActor
final class SSHBridge: ObservableObject {
    @Published private(set) var route: UUID?
    @Published private(set) var alias = ""
    @Published private(set) var message = ""
    private var process: Process?
    private var input: Pipe?
    var running: Bool { process != nil }

    func start(_ host: String) {
        guard !running else { return }
        let id = UUID()
        guard let args = SSHHost.bridgeArguments(host, route: id) else {
            message = "请填写 SSH 主机别名，不含 ssh 命令、参数或用户名。"
            return
        }
        let child = Process(), output = Pipe(), pipe = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        child.arguments = args
        child.environment = SSHHost.environment
        child.standardInput = pipe
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch { message = "未能启动系统 SSH。"; return }
        process = child
        input = pipe
        alias = host
        message = "正在连接 \(host)…"
        Task { [weak self] in
            do {
                for try await line in output.fileHandleForReading.bytes.lines {
                    guard self?.process === child else { return }
                    guard line == "AWB_READY" else { continue }
                    self?.route = id
                    self?.message = "已连接 \(host) · 本次连接码仅在此隧道运行时有效。"
                }
            } catch {}
            guard self?.process === child else { return }
            self?.stop()
            self?.message = "隧道已断开。请检查免交互 SSH 登录、转发权限和服务器上的 nc。"
        }
    }

    func stop() {
        try? input?.fileHandleForWriting.close()
        input = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
        route = nil
        alias = ""
        message = ""
    }
}
