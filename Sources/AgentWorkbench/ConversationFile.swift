import Darwin
import Foundation

enum ChatLink: Equatable {
    case web(URL)
    case file(String)

    // Decode a Markdown path exactly once. The phone already sends a decoded
    // path over RPC, so only the local renderer uses this initializer.
    init?(_ raw: String) {
        guard !raw.isEmpty, raw.utf8.count <= 16_384, !raw.contains("\\"),
              raw.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        if raw.lowercased().hasPrefix("https://") || raw.lowercased().hasPrefix("http://") {
            guard let url = URL(string: raw), url.host?.isEmpty == false, url.user == nil,
                  url.password == nil, (url.port ?? 0) <= 65535 else { return nil }
            self = .web(url)
            return
        }
        var value = String(raw.prefix { $0 != "#" && $0 != "?" })
        if value.lowercased().hasPrefix("file:///") { value.removeFirst("file://".count) }
        guard let path = value.removingPercentEncoding, !path.isEmpty, !path.hasPrefix("//"),
              !path.contains(":"), !path.contains("\\"), path.rangeOfCharacter(from: .controlCharacters) == nil
        else { return nil }
        self = .file(path)
    }
}

struct ConversationFile: Identifiable, Sendable {
    let url: URL
    let text: String?
    var id: URL { url }
    var isMarkdown: Bool { ["md", "mdx", "markdown"].contains(url.pathExtension.lowercased()) }
    private static let limit = 256 * 1024
    private static let denied = RemoteWorkbenchError.invalid("只能查看当前项目中可访问的普通文件。")
    private static let unsupported = RemoteWorkbenchError.invalid("仅支持预览不超过 256 KiB 的 UTF-8 文本文档。")

    private static func permitted(_ name: String) -> Bool {
        let pattern = #"(?i)secret|credential|password|passwd|auth\.|token|api[-_]?key|private[-_]?key|id_ed25519|id_rsa|access[-_]?key|密钥|密码|令牌|凭据|^(keys?|auth|login|cookies?|env|private)(\.|$)"#
        return !name.hasPrefix(".") && name.range(of: pattern, options: .regularExpression) == nil
    }

    static func read(workspace: String, path: String, allowReveal: Bool = false) throws -> Self {
        guard workspace.hasPrefix("/"), !path.isEmpty, path.utf8.count <= 4096, !path.hasPrefix("//"),
              !path.contains("\\"), !path.contains(":"), path.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw denied }
        let root = URL(fileURLWithPath: workspace, isDirectory: true).standardizedFileURL
        guard root.path != "/" else { throw denied }
        var relative = path
        if path.hasPrefix("/") {
            guard let base = [workspace, root.path].map({ $0.hasSuffix("/") ? $0 : $0 + "/" })
                .first(where: { path.hasPrefix($0) }) else { throw denied }
            relative.removeFirst(base.count)
        }
        let parts = relative.split(separator: "/").filter { $0 != "." }.map(String.init)
        guard !parts.isEmpty, parts.allSatisfy(permitted) else { throw denied }
        let url = root.appendingPathComponent(parts.joined(separator: "/"), isDirectory: false)
        let preview = ["md", "mdx", "markdown", "txt", "rst", "csv"].contains(url.pathExtension.lowercased())
        guard preview || allowReveal else { throw unsupported }

        // Anchor the lookup to the launch directory (macOS itself aliases
        // /var to /private/var). Refuse symlinks anywhere under that directory.
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw denied }
        defer { close(directory) }
        let fd = openat(directory, parts.joined(separator: "/"), O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw denied }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_flags & UInt32(UF_HIDDEN) == 0 else { throw denied }
        guard preview else { return Self(url: url, text: nil) }
        guard info.st_size <= limit else { throw unsupported }
        let bytes: Data
        do { bytes = try handle.read(upToCount: limit + 1) ?? Data() }
        catch { throw denied }
        guard bytes.count <= limit, let text = String(data: bytes, encoding: .utf8),
              text.range(of: #"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]"#, options: .regularExpression) == nil
        else { throw unsupported }
        return Self(url: url, text: text)
    }

    static func remotePreview(workspace: String, path: String) throws -> [String: String] {
        let file = try read(workspace: workspace, path: path)
        guard let text = file.text else { throw unsupported }
        return ["name": file.url.lastPathComponent, "text": text]
    }
}
