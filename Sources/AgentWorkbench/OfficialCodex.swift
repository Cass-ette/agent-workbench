import Foundation

enum OfficialCodex {
    static let profile = KeyProfile(id: "official-codex", name: "Codex 官方账号", gateway: nil)

    static func owns(_ entry: LocalHistoryEntry) -> Bool {
        entry.clientKind == .codex && !entry.isGlobal && entry.profile_id == profile.id
    }

    // Input is already sorted and scoped by project and client on the desktop.
    static func recent(in rows: [LocalHistoryEntry], officialOnly: Bool) -> LocalHistoryEntry? {
        rows.first { !$0.isArchived && (!officialOnly || owns($0)) }
    }

    enum Status: String, Decodable {
        case signedIn, signedOut, unknown

        var label: String {
            switch self {
            case .signedIn: "ChatGPT 已登录"
            case .signedOut: "尚未登录 ChatGPT"
            case .unknown: "登录状态待确认"
            }
        }
    }
    struct Response: Decodable { let status: Status }
    enum Action: String { case login, logout, status }

    // Never source an interactive shell or put login in an embedded/replayed
    // terminal. Use the same clean environment to locate Codex in both flows.
    static func environment(_ source: [String: String]) -> [String: String] {
        let keep = Set(["PATH", "SHELL", "HOME", "USER", "LOGNAME", "TMPDIR", "LC_ALL",
                        "SSL_CERT_FILE", "SSL_CERT_DIR", "SSH_AUTH_SOCK"])
        var env = source.filter { keep.contains($0.key) }
        env["HOME"] = NSHomeDirectory()
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = "en_US.UTF-8"
        for item in agentNetworkEnvironment(source) {
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            env[String(pair[0])] = String(pair[1])
        }
        return env
    }

    static func accountProcess(python: String, script: String, action: Action) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-I", script, "codex-official-" + action.rawValue]
        process.environment = environment(ProcessInfo.processInfo.environment)
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = action == .status ? Pipe() : FileHandle.nullDevice
        return process
    }

    static func launch(python: String, script: String, directory: String, history: LocalHistoryEntry?,
                       permissions: AgentPermissionMode) -> TerminalLaunchSpec {
        var args = ["-I", script, "codex-official-launch", "--workspace", directory,
                    "--permission-mode", permissions.rawValue]
        if let history {
            args += ["--history-ref", history.history_ref, "--session-id", history.sessionID]
        }
        return TerminalLaunchSpec(executable: python, arguments: args, workspace: directory,
                                  environment: environment(ProcessInfo.processInfo.environment).map { "\($0.key)=\($0.value)" })
    }
}
