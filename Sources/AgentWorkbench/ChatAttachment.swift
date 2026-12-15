import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Only local selections and completed, session-owned uploads become inputs.
/// The transcript can describe images, but never provides a URL for a preview.
struct ChatAttachment: Codable, Equatable, Sendable, Identifiable {
    enum Kind: String, Codable, Sendable { case image, file }
    let path: String
    let kind: Kind
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var label: String { (kind == .image ? "📷 " : "📎 ") + name }
    static let limit = 8
    static let maxBytes = 20 * 1024 * 1024

    static func local(_ url: URL) throws -> Self {
        guard url.isFileURL else { throw RemoteWorkbenchError.invalid("请选择本地文件。") }
        let file = url.standardizedFileURL
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize,
              size > 0, size <= maxBytes, FileManager.default.isReadableFile(atPath: file.path),
              file.path.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw RemoteWorkbenchError.invalid("请选择可读取的非空普通文件，每个文件最多 20 MB。")
        }
        let types: [String: UTType] = ["png": .png, "jpg": .jpeg, "jpeg": .jpeg, "webp": .webP]
        if let type = types[file.pathExtension.lowercased()] {
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  CGImageSourceGetType(source) as String? == type.identifier,
                  CGImageSourceGetCount(source) > 0 else {
                throw RemoteWorkbenchError.invalid("无法识别图片「\(file.lastPathComponent)」，请检查格式。")
            }
            return Self(path: file.path, kind: .image)
        }
        return Self(path: file.path, kind: .file)
    }

    static func validate(_ items: [Self]) throws {
        guard items.count <= limit, Set(items.map(\.path)).count == items.count else {
            throw RemoteWorkbenchError.invalid("最多添加 8 个不同附件。")
        }
        for item in items {
            guard item.path.hasPrefix("/"), try Self.local(URL(fileURLWithPath: item.path)) == item else {
                throw RemoteWorkbenchError.invalid("附件已变化，请重新选择。")
            }
        }
    }

    static func adding(_ urls: [URL], to old: [Self]) throws -> [Self] {
        var next = old
        for url in urls {
            let item = try local(url)
            if !next.contains(item) { next.append(item) }
            guard next.count <= limit else { throw RemoteWorkbenchError.invalid("每条消息最多添加 8 个附件。") }
        }
        return next
    }

    @MainActor
    static func pasted(_ board: NSPasteboard, into old: [Self],
                       directory: URL = FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent(".config/agent-workbench/attachments")) throws -> [Self]? {
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { return try adding(urls, to: old) }
        guard NSImage.canInit(with: board) else { return nil }
        guard old.count < limit else { throw RemoteWorkbenchError.invalid("每条消息最多添加 8 个附件。") }
        guard let file = try ClipboardAttachment.saveImage(from: board, in: directory) else {
            throw RemoteWorkbenchError.invalid("无法读取剪贴板图片，请另存文件后再添加。")
        }
        return try adding([file], to: old)
    }

    func thumbnail() -> CGImage? {
        guard kind == .image,
              let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 144
        ] as CFDictionary)
    }
}
