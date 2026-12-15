import SwiftUI
import AppKit

struct ChatAttachmentStrip: View {
    @Binding var items: [ChatAttachment]
    @Environment(\.workbenchPalette) private var palette

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(items) { file in
                    HStack(spacing: 7) {
                        Thumbnail(file: file)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: file.name).font(.system(size: 12, weight: .medium))
                                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 136, alignment: .leading)
                            Text(file.kind == .image ? "图片 · 发送图像" : "文件 · 引用路径")
                                .font(.system(size: 11)).foregroundStyle(palette.color("muted"))
                        }
                        Button { items.removeAll { $0 == file } } label: {
                            Image(systemName: "xmark").frame(width: 20, height: 26)
                        }
                        .buttonStyle(.plain).accessibilityLabel("移除 \(file.name)")
                    }
                    .padding(7).background(palette.color("mantle"), in: RoundedRectangle(cornerRadius: 9))
                    .help(file.path)
                }
            }
        }
    }

    private struct Thumbnail: View {
        let file: ChatAttachment
        @State private var thumbnail: CGImage?
        var body: some View {
            Group {
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 2).resizable().scaledToFill()
                } else {
                    Image(systemName: file.kind == .image ? "photo" : "doc").font(.title2)
                }
            }
            .frame(width: 36, height: 36).clipShape(RoundedRectangle(cornerRadius: 5))
            .task(id: file) {
                let result = await Task.detached(priority: .utility) { [file] in file.thumbnail() }.value
                if !Task.isCancelled { thumbnail = result }
            }
        }
    }
}

/// Keep the system text editor and IME. Only intercept pasteboard types the
/// selected conversation can represent, leaving ordinary text and undo native.
final class ChatTextView: NSTextView {
    var attach: ((NSPasteboard) -> Bool)?
    var send: (() -> Void)?
    var onChange: ((String) -> Void)?
    var onFocus: ((Bool) -> Void)?
    static let attachmentTypes: [NSPasteboard.PasteboardType] = [.fileURL, .png, .tiff, .init("public.jpeg")]

    override func didChangeText() {
        super.didChangeText()
        onChange?(string)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window, isEditable, !isHiddenOrHasHiddenAncestor {
            registerForDraggedTypes(registeredDraggedTypes + Self.attachmentTypes)
            window.makeFirstResponder(self)
        }
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result { onFocus?(true) }
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result { onFocus?(false) }
        return result
    }

    override func paste(_ sender: Any?) {
        if attach?(.general) != true { super.paste(sender) }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), isEditable,
           NSPasteboard.general.availableType(from: Self.attachmentTypes) != nil { return true }
        return super.validateUserInterfaceItem(item)
    }

    override func keyDown(with event: NSEvent) {
        if !hasMarkedText(), event.keyCode == 36 || event.keyCode == 76,
           event.modifierFlags.intersection([.control, .option, .shift]).isEmpty {
            send?()
            return
        }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .control,
           event.charactersIgnoringModifiers?.lowercased() == "v", attach?(.general) == true { return }
        super.keyDown(with: event)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if sender.draggingPasteboard.availableType(from: Self.attachmentTypes) != nil {
            return isEditable && !isHiddenOrHasHiddenAncestor ? .copy : []
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if sender.draggingPasteboard.availableType(from: Self.attachmentTypes) != nil { return draggingEntered(sender) }
        return super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if sender.draggingPasteboard.availableType(from: Self.attachmentTypes) != nil {
            return isEditable && !isHiddenOrHasHiddenAncestor && attach?(sender.draggingPasteboard) == true
        }
        return super.performDragOperation(sender)
    }
}

struct ChatDraftField: NSViewRepresentable {
    @Binding var draft: String
    @Binding var focused: Bool
    let placeholder: String
    let closed: Bool
    let attach: (NSPasteboard) -> Bool
    let send: () -> Void
    @Environment(\.workbenchPalette) private var palette

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        let editor = ChatTextView(frame: .zero)
        editor.isRichText = false
        editor.drawsBackground = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.allowsUndo = true
        editor.font = .systemFont(ofSize: 15)
        editor.textContainerInset = .zero
        editor.textContainer?.lineFragmentPadding = 0
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        guard let editor = view.documentView as? ChatTextView else { return }
        editor.isEditable = !closed
        editor.textColor = NSColor(palette.color("text"))
        editor.insertionPointColor = NSColor(palette.color("text"))
        editor.setAccessibilityLabel(placeholder)
        editor.attach = attach
        editor.send = send
        editor.onChange = { draft = $0 }
        editor.onFocus = { active in DispatchQueue.main.async { focused = active } }
        if editor.string != draft && !editor.hasMarkedText() { editor.string = draft }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let bounds = ((draft + " ") as NSString).boundingRect(with: NSSize(width: width, height: 120),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: NSFont.systemFont(ofSize: 15)])
        return .init(width: width, height: min(120, max(22, ceil(bounds.height) + 3)))
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: ()) {
        guard let editor = view.documentView as? ChatTextView else { return }
        editor.unregisterDraggedTypes()
        editor.attach = nil
        editor.onChange = nil
        editor.send = nil
        editor.onFocus = nil
    }
}
