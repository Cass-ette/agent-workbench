import Foundation

/// A local bookmark, never a saved process. In particular do not encode a
/// launch spec, an inferred title (often the first prompt), or a transcript.
struct WorkspaceTab: Codable, Equatable, Identifiable {
    let id: UUID
    let client: ClientKind
    let workspace: String
    let profileID: String
    let model: String
    let isGlobal: Bool
    var title: String?
    var reference: String?
    var thread: String?
    var conversation: Bool
    var sshHost: String?

    var hasIdentity: Bool { reference != nil || thread != nil }
    var workspaceName: String { (workspace as NSString).lastPathComponent }
    var projectKey: String { sshHost.map { "\($0):\(workspace)" } ?? workspace }

    func matches(_ row: LocalHistoryEntry) -> Bool {
        guard sshHost == nil, hasIdentity, !row.isArchived, row.client == client.rawValue, row.isGlobal == isGlobal,
              row.profile_id == profileID, !row.workspace.isEmpty, !row.history_ref.isEmpty, !row.sessionID.isEmpty,
              reference == nil || reference == row.history_ref, thread == nil || thread == row.sessionID else { return false }
        return workspace == row.workspace ||
            URL(fileURLWithPath: workspace).resolvingSymlinksInPath().path ==
            URL(fileURLWithPath: row.workspace).resolvingSymlinksInPath().path
    }

    func resolve(_ rows: [LocalHistoryEntry]) -> LocalHistoryEntry? {
        let exact = rows.filter(matches)
        return exact.count == 1 ? exact.first : nil
    }
}

struct WorkspaceTabs: Codable, Equatable {
    var tabs: [WorkspaceTab] = []
    var selected: UUID?

    mutating func move(_ id: UUID, relativeTo target: UUID, after: Bool) {
        guard id != target, let source = tabs.firstIndex(where: { $0.id == id }),
              tabs.contains(where: { $0.id == target }) else { return }
        let tab = tabs.remove(at: source)
        if let index = tabs.firstIndex(where: { $0.id == target }) {
            tabs.insert(tab, at: index + (after ? 1 : 0))
        }
    }

    static func read(_ url: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        let result = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard Set(result.tabs.map(\.id)).count == result.tabs.count,
              result.tabs.allSatisfy({ tab in
                  if let host = tab.sshHost { return SSHHost.valid(host) && !tab.workspace.isEmpty }
                  return tab.workspace.hasPrefix("/") && tab.thread != "" && tab.reference != ""
              }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return result
    }

    func write(_ url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let temp = directory.appendingPathComponent(".tabs-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: temp.path, contents: try JSONEncoder().encode(self),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? FileManager.default.removeItem(at: temp) }
        guard rename(temp.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}
