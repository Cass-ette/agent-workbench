import Foundation

struct GitFileChange: Identifiable, Equatable, Sendable {
    var id: String { path }
    let path: String
    let status: String // modified, added, deleted, renamed, untracked, conflict
    let staged: Bool
    let added: Int
    let removed: Int
}

struct GitStatusSnapshot: Equatable, Sendable {
    let isRepo: Bool
    let root: String
    let branch: String
    let isWorktree: Bool
    let files: [GitFileChange]
    let totalAdded: Int
    let totalRemoved: Int
    let truncated: Bool

    static let empty = Self(isRepo: false, root: "", branch: "", isWorktree: false,
                            files: [], totalAdded: 0, totalRemoved: 0, truncated: false)
}

struct GitFileDiff: Equatable, Sendable {
    let path: String
    let diff: String
    let truncated: Bool
    let binary: Bool
}

struct GitWorktree: Identifiable, Equatable, Sendable {
    var id: String { path }
    let path: String
    let branch: String
    let head: String
    let isMain: Bool
    let isCurrent: Bool
    let dirty: Bool
}

enum GitWorkspaceError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): text }
    }
}

enum GitWorkspace {
    static let maxFiles = 200
    static let maxDiffBytes = 256 * 1024
    static let maxUntrackedBytes = 64 * 1024
    static let maxSearchFiles = 24

    static var defaultWorktreesBase: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AgentWorkbench/worktrees", isDirectory: true)
    }

    private static func runGit(_ args: [String], in directory: String) throws -> (status: Int32, stdout: Data, stderr: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = env
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, outData, errData)
    }

    private static func repoRoot(for workspace: String) throws -> URL? {
        var isDir: ObjCBool = false
        guard !workspace.isEmpty, FileManager.default.fileExists(atPath: workspace, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        let result = try runGit(["rev-parse", "--show-toplevel"], in: workspace)
        guard result.status == 0 else { return nil }
        let path = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath()
    }

    static func validateRelativePath(_ path: String) throws -> String {
        guard !path.isEmpty, path.utf8.count <= 2048, !path.contains("\0"), !path.contains("\\"), !path.hasPrefix("/") else {
            throw GitWorkspaceError.message("文件路径无效")
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw GitWorkspaceError.message("文件路径不能包含父级或无效路径")
        }
        return path
    }

    static func validateWorktreeName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./"))
        guard !trimmed.isEmpty, trimmed.count <= 60,
              !trimmed.hasPrefix("-"), !trimmed.hasPrefix("/"), !trimmed.hasSuffix("/"), !trimmed.hasSuffix("."),
              !trimmed.contains(".."), !trimmed.contains("//"),
              trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) && $0.isASCII }) else {
            throw GitWorkspaceError.message("Worktree 名称仅支持字母、数字、-、_、. 与 /（1-60 字符）。")
        }
        return trimmed
    }

    private static func isInside(root: URL, target: URL) -> Bool {
        let rootPath = root.resolvingSymlinksInPath().path
        let targetPath = target.resolvingSymlinksInPath().path
        return targetPath == rootPath || targetPath.hasPrefix(rootPath + "/")
    }

    private static func currentBranch(in root: URL) -> String {
        if let sym = try? runGit(["symbolic-ref", "--short", "HEAD"], in: root.path), sym.status == 0 {
            let name = String(decoding: sym.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        if let sha = try? runGit(["rev-parse", "--short", "HEAD"], in: root.path), sha.status == 0 {
            let text = String(decoding: sha.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return "detached@\(text)" }
        }
        return "HEAD"
    }

    private static func parseNumstat(_ data: Data, into counts: inout [String: (Int, Int)]) {
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            let add = Int(parts[0]) ?? 0
            let rem = Int(parts[1]) ?? 0
            let key = String(parts[2])
            let prev = counts[key] ?? (0, 0)
            counts[key] = (prev.0 + add, prev.1 + rem)
        }
    }

    static func status(workspace: String) throws -> GitStatusSnapshot {
        guard let root = try repoRoot(for: workspace) else { return .empty }
        let branch = currentBranch(in: root)
        var dotGitDir: ObjCBool = false
        let dotGitExists = FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path, isDirectory: &dotGitDir)
        let isWorktree = dotGitExists && !dotGitDir.boolValue

        let statusOut = try runGit(["status", "--porcelain=v1", "-z", "-uall"], in: root.path)
        guard statusOut.status == 0 else { throw GitWorkspaceError.message("读取 Git 状态失败") }

        var counts: [String: (Int, Int)] = [:]
        if let diff = try? runGit(["diff", "--numstat", "--no-ext-diff"], in: root.path), diff.status == 0 {
            parseNumstat(diff.stdout, into: &counts)
        }
        if let cached = try? runGit(["diff", "--cached", "--numstat", "--no-ext-diff"], in: root.path), cached.status == 0 {
            parseNumstat(cached.stdout, into: &counts)
        }

        let records = statusOut.stdout.split(separator: 0, omittingEmptySubsequences: false)
        var files: [GitFileChange] = []
        var totalAdded = 0
        var totalRemoved = 0
        var truncated = false
        var idx = 0
        while idx < records.count {
            let record = records[idx]
            idx += 1
            guard record.count >= 4 else { continue }
            let x = Character(UnicodeScalar(record[record.startIndex]))
            let y = Character(UnicodeScalar(record[record.index(after: record.startIndex)]))
            let pathStart = record.index(record.startIndex, offsetBy: 3)
            let path = String(decoding: record[pathStart...], as: UTF8.self)
            if x == "R" || x == "C" || y == "R" || y == "C" { idx += 1 }
            guard !path.isEmpty else { continue }
            let status: String
            if x == "?" && y == "?" { status = "untracked" }
            else if x == "U" || y == "U" || (x == "A" && y == "A") || (x == "D" && y == "D") { status = "conflict" }
            else if x == "R" || y == "R" { status = "renamed" }
            else if x == "A" || y == "A" { status = "added" }
            else if x == "D" || y == "D" { status = "deleted" }
            else { status = "modified" }
            let staged = x != " " && x != "?"
            var (added, removed) = counts[path] ?? (0, 0)
            if status == "untracked" {
                let full = root.appendingPathComponent(path)
                if isInside(root: root, target: full),
                   let values = try? full.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                   values.isRegularFile == true, values.isSymbolicLink != true,
                   (values.fileSize ?? Int.max) <= maxUntrackedBytes,
                   let data = try? Data(contentsOf: full), !data.contains(0) {
                    added = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).count
                }
            }
            totalAdded += added
            totalRemoved += removed
            if files.count < maxFiles {
                files.append(GitFileChange(path: path, status: status, staged: staged, added: added, removed: removed))
            } else {
                truncated = true
            }
        }
        return GitStatusSnapshot(isRepo: true, root: root.path, branch: branch, isWorktree: isWorktree,
                                 files: files, totalAdded: totalAdded, totalRemoved: totalRemoved, truncated: truncated)
    }

    private static func truncateUTF8(_ text: String, limit: Int) -> (String, Bool) {
        let data = Data(text.utf8)
        guard data.count > limit else { return (text, false) }
        var end = limit
        while end > 0 && (data[end] & 0xC0) == 0x80 { end -= 1 }
        return (String(decoding: data.prefix(end), as: UTF8.self), true)
    }

    static func fileDiff(workspace: String, path: String) throws -> GitFileDiff {
        let rel = try validateRelativePath(path)
        guard let root = try repoRoot(for: workspace) else { throw GitWorkspaceError.message("当前目录不是 Git 仓库") }
        let full = root.appendingPathComponent(rel)
        guard isInside(root: root, target: full) else { throw GitWorkspaceError.message("文件路径超出仓库范围") }

        let hasHead = (try? runGit(["rev-parse", "--verify", "HEAD"], in: root.path))?.status == 0
        let diffOut: (status: Int32, stdout: Data, stderr: Data)
        if hasHead {
            diffOut = try runGit(["diff", "HEAD", "--no-ext-diff", "--no-color", "--", rel], in: root.path)
        } else {
            let cached = try runGit(["diff", "--cached", "--no-ext-diff", "--no-color", "--", rel], in: root.path)
            diffOut = cached.status == 0 && !cached.stdout.isEmpty
                ? cached
                : try runGit(["diff", "--no-ext-diff", "--no-color", "--", rel], in: root.path)
        }
        if diffOut.status == 0 && !diffOut.stdout.isEmpty {
            let text = String(decoding: diffOut.stdout, as: UTF8.self)
            let binary = text.contains("Binary files ") && text.contains(" differ")
            let (clipped, truncated) = truncateUTF8(text, limit: maxDiffBytes)
            return GitFileDiff(path: rel, diff: clipped, truncated: truncated, binary: binary)
        }
        guard let values = try? full.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else {
            return GitFileDiff(path: rel, diff: "", truncated: false, binary: false)
        }
        if (values.fileSize ?? Int.max) > maxUntrackedBytes {
            return GitFileDiff(path: rel, diff: "", truncated: true, binary: false)
        }
        let data = try Data(contentsOf: full)
        if data.contains(0) {
            return GitFileDiff(path: rel, diff: "", truncated: false, binary: true)
        }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        var synthetic = "--- /dev/null\n+++ b/\(rel)\n@@ -0,0 +1,\(lines.count) @@\n"
        for line in lines { synthetic += "+\(line)\n" }
        let (clipped, truncated) = truncateUTF8(synthetic, limit: maxDiffBytes)
        return GitFileDiff(path: rel, diff: clipped, truncated: truncated, binary: false)
    }

    static func revertFile(workspace: String, path: String, untracked: Bool) throws {
        let rel = try validateRelativePath(path)
        guard let root = try repoRoot(for: workspace) else { throw GitWorkspaceError.message("当前目录不是 Git 仓库") }
        let full = root.appendingPathComponent(rel)
        guard isInside(root: root, target: full) else { throw GitWorkspaceError.message("文件路径超出仓库范围") }
        if untracked {
            let values = try full.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw GitWorkspaceError.message("仅支持删除普通未跟踪文件")
            }
            try FileManager.default.removeItem(at: full)
            return
        }
        let hasHead = (try? runGit(["rev-parse", "--verify", "HEAD"], in: root.path))?.status == 0
        let out = hasHead
            ? try runGit(["restore", "--source=HEAD", "--staged", "--worktree", "--", rel], in: root.path)
            : try runGit(["rm", "--cached", "--", rel], in: root.path)
        if out.status != 0 {
            let err = String(decoding: out.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw GitWorkspaceError.message(err.isEmpty ? "撤销文件改动失败" : err)
        }
    }

    static func listWorktrees(workspace: String) throws -> [GitWorktree] {
        guard let root = try repoRoot(for: workspace) else { return [] }
        let out = try runGit(["worktree", "list", "--porcelain"], in: root.path)
        guard out.status == 0 else { throw GitWorkspaceError.message("读取 Git Worktree 列表失败") }
        var items: [GitWorktree] = []
        var path = "", head = "", branch = ""
        var first = true
        func flush() {
            guard !path.isEmpty else { return }
            let canonical = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let dirty: Bool
            if let st = try? runGit(["status", "--porcelain"], in: canonical.path) {
                dirty = st.status == 0 && !st.stdout.isEmpty
            } else {
                dirty = false
            }
            let shortHead = String(head.prefix(7))
            let display = branch.isEmpty ? (shortHead.isEmpty ? "detached" : "detached@\(shortHead)") : branch
            items.append(GitWorktree(path: canonical.path, branch: display, head: shortHead,
                                     isMain: first, isCurrent: canonical.path == root.path, dirty: dirty))
            first = false; path = ""; head = ""; branch = ""
        }
        for line in String(decoding: out.stdout, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { flush() }
            else if trimmed.hasPrefix("worktree ") { path = String(trimmed.dropFirst("worktree ".count)) }
            else if trimmed.hasPrefix("HEAD ") { head = String(trimmed.dropFirst("HEAD ".count)) }
            else if trimmed.hasPrefix("branch ") {
                let raw = String(trimmed.dropFirst("branch ".count))
                branch = raw.hasPrefix("refs/heads/") ? String(raw.dropFirst("refs/heads/".count)) : raw
            }
        }
        flush()
        return items
    }

    static func createWorktree(workspace: String, name: String, baseDirectory: URL = defaultWorktreesBase) throws -> GitWorktree {
        let clean = try validateWorktreeName(name)
        guard let root = try repoRoot(for: workspace) else {
            throw GitWorkspaceError.message("当前目录不是 Git 仓库，无法创建 Worktree。")
        }
        let repoName = root.lastPathComponent.isEmpty ? "repo" : root.lastPathComponent
        let slug = clean.replacingOccurrences(of: "/", with: "-")
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let target = baseDirectory.appendingPathComponent("\(repoName)-\(slug)")
        guard !FileManager.default.fileExists(atPath: target.path) else {
            throw GitWorkspaceError.message("同名 Worktree 目录已存在，请换一个名称。")
        }
        let branchName = "wt/\(clean)"
        let out = try runGit(["worktree", "add", "-b", branchName, target.path, "HEAD"], in: root.path)
        if out.status != 0 {
            let err = String(decoding: out.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw GitWorkspaceError.message(err.isEmpty ? "创建 Git Worktree 失败" : err)
        }
        let canonical = target.resolvingSymlinksInPath()
        let head: String
        if let headOut = try? runGit(["rev-parse", "--short", "HEAD"], in: canonical.path), headOut.status == 0 {
            head = String(decoding: headOut.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            head = ""
        }
        return GitWorktree(path: canonical.path, branch: branchName, head: head, isMain: false, isCurrent: false, dirty: false)
    }

    static func removeWorktree(workspace: String, targetPath: String) throws {
        guard let root = try repoRoot(for: workspace) else { throw GitWorkspaceError.message("当前目录不是 Git 仓库") }
        let target = URL(fileURLWithPath: targetPath).resolvingSymlinksInPath().path
        let list = try listWorktrees(workspace: root.path)
        guard let entry = list.first(where: { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == target }) else {
            throw GitWorkspaceError.message("目标目录不是当前仓库已注册的 Worktree")
        }
        guard !entry.isMain else { throw GitWorkspaceError.message("不能删除主仓库目录") }
        guard !entry.dirty else { throw GitWorkspaceError.message("该 Worktree 仍有未提交改动，请先提交或回退后再移除。") }
        let out = try runGit(["worktree", "remove", target], in: root.path)
        if out.status != 0 {
            let err = String(decoding: out.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw GitWorkspaceError.message(err.isEmpty ? "移除 Worktree 失败" : err)
        }
    }

    static func listFiles(workspace: String, query: String, limit: Int = maxSearchFiles) -> [String] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let cap = max(1, min(limit, maxSearchFiles))
        if let root = try? repoRoot(for: workspace),
           let out = try? runGit(["ls-files", "--cached", "--others", "--exclude-standard", "-z"], in: root.path),
           out.status == 0 {
            var results: [String] = []
            var seen = Set<String>()
            for chunk in out.stdout.split(separator: 0) where !chunk.isEmpty {
                let path = String(decoding: chunk, as: UTF8.self)
                guard seen.insert(path).inserted else { continue }
                if needle.isEmpty || path.localizedCaseInsensitiveContains(needle) {
                    results.append(path)
                    if results.count >= cap { break }
                }
            }
            return results
        }
        return []
    }
}
