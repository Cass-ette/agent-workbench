import Foundation

enum AntigravityCLI {
    static var executable: String? {
        let managed = NSHomeDirectory() + "/.config/agent-workbench/clients/agy/current/bin/agy"
        if FileManager.default.isExecutableFile(atPath: managed) { return managed }
        return systemExecutable
    }

    static var systemExecutable: String? {
        let directories = (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":")
            + [NSHomeDirectory() + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        return directories.filter { $0.hasPrefix("/") }.map { ($0 as NSString).appendingPathComponent("agy") }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
