import SwiftUI
import WebKit

/// One offline page for the visible transcript. Only message text and appearance
/// are passed in. Approval controls, commands and the composer remain native.
struct ChatMarkdownView: NSViewRepresentable {
    let messages: [ChatSnapshot.Message]
    let client: ClientKind
    let palette: WorkbenchPalette
    let page: URL
    @Binding var height: CGFloat
    @Binding var failed: Bool
    var preview = false
    var scrollable = false
    var scrollToLatestToken = 0
    var onFollowingChange: (Bool) -> Void = { _ in }
    var onLink: (ChatLink) -> Void = { _ in }

    @MainActor private static let sharedDataStore = WKWebsiteDataStore.nonPersistent()
    @MainActor private static var iconBase64Cache: [ClientKind: String] = [:]

    @MainActor private static func cachedIconBase64(for client: ClientKind) -> String? {
        if let cached = iconBase64Cache[client] { return cached }
        guard let png = harnessIconPNG(for: client) else { return nil }
        let encoded = png.base64EncodedString()
        iconBase64Cache[client] = encoded
        return encoded
    }

    // Render the vector artwork directly at 4× the 18 CSS px mark. NSImage's
    // default TIFF representation is only 18 pixels, even on Retina displays.
    static func harnessIconPNG(for client: ClientKind) -> Data? {
        guard let resources = pageURL?.deletingLastPathComponent().deletingLastPathComponent() else { return nil }
        let url = resources.appendingPathComponent("Harness/\(client.rawValue).pdf")
        let pixels = 18 * 4
        guard let document = CGPDFDocument(url as CFURL), let page = document.page(at: 1),
              let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let box = page.getBoxRect(.mediaBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let scale = CGFloat(pixels) / max(box.width, box.height)
        context.translateBy(x: CGFloat(pixels) / 2, y: CGFloat(pixels) / 2)
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -box.midX, y: -box.midY)
        context.drawPDFPage(page)
        guard let image = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    static let pageURL: URL? = {
        if let resource = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "ChatMarkdown") {
            return resource
        }
        // SwiftPM development runs and tests have no application bundle.
        guard Bundle.main.bundleURL.pathExtension != "app" else { return nil }
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/ChatMarkdown/index.html")
        return FileManager.default.isReadableFile(atPath: file.path) ? file : nil
    }()

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        makePage(context.coordinator)
    }

    func makePage(_ coordinator: Coordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = Self.sharedDataStore
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(coordinator, name: "transcript")
        let view = TranscriptPage(frame: .zero, configuration: configuration)
        view.ownScroll = scrollable
        view.navigationDelegate = coordinator
        view.underPageBackgroundColor = NSColor(hex: palette["base"])
        view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.update(self, in: view)
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.ready = false
        view.navigationDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "transcript")
        view.stopLoading()
    }

    // In non-scrollable embedded tests, let the outer scroll view handle vertical gestures.
    // In scrollable mode, let WebKit handle 120Hz viewport-bounded scrolling natively.
    private final class TranscriptPage: WKWebView {
        var ownScroll = false
        override func scrollWheel(with event: NSEvent) {
            if !ownScroll, abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), let scroll = enclosingScrollView {
                scroll.scrollWheel(with: event)
            } else {
                super.scrollWheel(with: event)
            }
        }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private var current: ChatMarkdownView
        private var sent: [ChatSnapshot.Message] = []
        private var theme: String?
        private var lastScrollable: Bool?
        private var lastScrollToken = 0
        private var rendering = false
        var ready = false

        init(_ parent: ChatMarkdownView) {
            current = parent
            lastScrollToken = parent.scrollToLatestToken
        }

        func update(_ state: ChatMarkdownView, in view: WKWebView) {
            current = state
            if let pageView = view as? TranscriptPage { pageView.ownScroll = state.scrollable }
            view.underPageBackgroundColor = NSColor(hex: state.palette["base"])
            if ready && state.scrollToLatestToken != lastScrollToken {
                lastScrollToken = state.scrollToLatestToken
                view.evaluateJavaScript("window.scrollToLatest && window.scrollToLatest()")
            }
            guard ready, !rendering, !state.failed,
                  state.messages != sent || theme != state.palette.name || lastScrollable != state.scrollable else { return }
            let keep = lastScrollable == state.scrollable ? zip(sent, state.messages).prefix { $0 == $1 }.count : 0
            let delta = state.messages.dropFirst(keep).map { ["role": $0.role.rawValue, "text": $0.text] }
            var colors = state.palette.colors
            colors["heading"] = state.palette == .light ? "#ae460c" : state.palette["peach"]
            var patch: [String: Any] = ["keep": keep, "messages": delta, "title": state.client.title,
                                        "colors": colors, "preview": state.preview, "scrollable": state.scrollable]
            if theme == nil, !state.preview, let icon = ChatMarkdownView.cachedIconBase64(for: state.client) {
                patch["icon"] = icon
            }
            sent = state.messages
            theme = state.palette.name
            lastScrollable = state.scrollable
            rendering = true
            // JS source is constant. Pass user/model data through WebKit's
            // argument bridge, never through an interpolated script or HTML.
            view.callAsyncJavaScript("return window.updateChat(patch)", arguments: ["patch": patch],
                                     in: nil, in: .page) { [weak self, weak view] result in
                guard let self, let view, self.ready else { return }
                self.rendering = false
                guard case .success(let value) = result, let height = value as? NSNumber else {
                    self.current.failed = true
                    return
                }
                self.apply(height)
                // Coalesce chunks received while WebKit was formatting the previous one.
                self.update(self.current, in: view)
            }
        }

        private func apply(_ value: NSNumber) {
            let height = CGFloat(value.doubleValue)
            if height.isFinite && height > 0 && height != current.height {
                current.height = height
            }
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard ready, message.frameInfo.isMainFrame, message.frameInfo.request.url == current.page,
                  let data = message.body as? [String: Any] else { return }
            if let following = data["following"] as? Bool {
                current.onFollowingChange(following)
            } else if let height = data["height"] as? NSNumber {
                apply(height)
            } else if let href = data["link"] as? String, let link = ChatLink(href) {
                current.onLink(link)
            } else if let text = data["copy"] as? String, text.utf8.count <= 1024 * 1024 {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url, action.targetFrame?.isMainFrame == true else { return .cancel }
            if !ready && url == current.page && action.navigationType == .other { return .allow }
            return .cancel
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard webView.url == current.page else { current.failed = true; return }
            ready = true
            update(current, in: webView)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            current.failed = true
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            current.failed = true
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { current.failed = true }
    }
}
