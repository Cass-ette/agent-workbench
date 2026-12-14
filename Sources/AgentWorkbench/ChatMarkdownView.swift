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
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(coordinator, name: "transcript")
        let view = TranscriptPage(frame: .zero, configuration: configuration)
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

    // Keep the original scroll view in charge of vertical positioning. Horizontal
    // gestures still reach wide tables, equations and code blocks.
    private final class TranscriptPage: WKWebView {
        override func scrollWheel(with event: NSEvent) {
            if abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), let scroll = enclosingScrollView {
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
        private var rendering = false
        var ready = false

        init(_ parent: ChatMarkdownView) { current = parent }

        func update(_ state: ChatMarkdownView, in view: WKWebView) {
            current = state
            guard ready, !rendering, !state.failed,
                  state.messages != sent || theme != state.palette.name else { return }
            let keep = zip(sent, state.messages).prefix { $0 == $1 }.count
            let delta = state.messages.dropFirst(keep).map { ["role": $0.role.rawValue, "text": $0.text] }
            var patch: [String: Any] = ["keep": keep, "messages": delta, "title": state.client.title,
                                        "colors": state.palette.colors]
            if theme == nil,
               let url = Bundle.main.url(forResource: state.client.rawValue, withExtension: "pdf", subdirectory: "Harness"),
               let data = NSImage(contentsOf: url)?.tiffRepresentation,
               let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) {
                patch["icon"] = png.base64EncodedString()
            }
            sent = state.messages
            theme = state.palette.name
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
            if let height = data["height"] as? NSNumber {
                apply(height)
            } else if let text = data["copy"] as? String, text.utf8.count <= 1024 * 1024 {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url, action.targetFrame?.isMainFrame == true else { return .cancel }
            if !ready && url == current.page && action.navigationType == .other { return .allow }
            if action.navigationType == .linkActivated, ["https", "http"].contains(url.scheme?.lowercased()),
               url.host != nil, url.user == nil, url.password == nil {
                NSWorkspace.shared.open(url)
            }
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
