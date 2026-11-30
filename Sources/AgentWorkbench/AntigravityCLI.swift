import Foundation
import SwiftUI

struct AgyConversation: Identifiable, Equatable, Sendable {
    let id: String
    let modified: String
    let status: String
    let title: String
}

enum AntigravityCLI {
    static var executable: String? {
        let directories = (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":")
            + [NSHomeDirectory() + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        return directories.filter { $0.hasPrefix("/") }.map { ($0 as NSString).appendingPathComponent("agy") }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func parseList(_ output: String) throws -> [AgyConversation] {
        let lines = output.components(separatedBy: .newlines)
        if lines.contains(where: { $0.hasPrefix("Saved conversations: 0 ") || $0.hasPrefix("No saved conversations") }) { return [] }
        guard lines.contains(where: { $0.hasPrefix("ID ") && $0.contains("MODIFIED") && $0.contains("TITLE") }) else {
            throw AgyError("无法识别 agy 会话列表，请检查 CLI 版本。")
        }
        return try lines.compactMap { line in
            let fields = line.split(maxSplits: 6, whereSeparator: { $0.isWhitespace })
            guard let id = fields.first, UUID(uuidString: String(id)) != nil else { return nil }
            guard fields.count >= 6 else { throw AgyError("agy 返回的会话记录缺少字段。") }
            return AgyConversation(id: String(id), modified: "\(fields[3]) \(fields[4])",
                                   status: String(fields[5]), title: fields.count == 7 ? fields[6].trimmingCharacters(in: .whitespaces) : "")
        }
    }

    static func conversations() async throws -> [AgyConversation] {
        guard let executable else { throw AgyError("找不到 agy。请先安装 Antigravity CLI，再重新打开会话列表。") }
        return try await Task.detached {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["conversations", "list", "--sort", "age", "--limit", "0"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw AgyError("读取会话失败，请在终端检查 agy conversations list。") }
            return try parseList(String(decoding: bytes, as: UTF8.self))
        }.value
    }
}

private struct AgyError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct AgyHistorySheet: View {
    @ObservedObject var model: ManagerModel
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [AgyConversation] = []
    @State private var error = ""
    @State private var loading = true
    @State private var search = ""
    @State private var resumeError = ""
    @State private var loadedContext: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("Antigravity 会话").font(.headline); Spacer(); Button("关闭") { dismiss() } }
            Text(model.usesSystemCLI ? "系统 agy 会话 · 恢复目录：\(model.workspace)" : "当前配置和模型的会话 · \(model.workspace)").font(.callout).foregroundStyle(.secondary)
            TextField("搜索标题或会话 ID", text: $search)
            if !resumeError.isEmpty { Text(resumeError).foregroundStyle(.secondary) }
            if loading { ProgressView() }
            else if !error.isEmpty { Text(error).foregroundStyle(.secondary) }
            else if rows.isEmpty { Text("暂无 agy 会话") }
            else {
                List(rows.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.id.contains(search) }) { row in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(row.title.isEmpty ? row.id : row.title).lineLimit(2)
                            Text("\(row.modified) · \(row.status)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("恢复") {
                            if model.resumeAgy(row) { dismiss() } else { resumeError = model.statusMessage }
                        }.disabled(loadedContext != model.agyHistoryContext)
                    }
                }
            }
            Spacer(minLength: 0)
        }.padding(20).frame(minWidth: 540, minHeight: 360)
        .task(id: model.agyHistoryContext) {
            let context = model.agyHistoryContext
            loading = true
            error = ""
            rows = []
            do {
                let found = try await model.agyConversations()
                guard !Task.isCancelled, context == model.agyHistoryContext else { return }
                rows = found
                loadedContext = context
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            loading = false
        }
    }
}
