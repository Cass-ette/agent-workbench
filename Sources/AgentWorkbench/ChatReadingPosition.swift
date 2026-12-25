import SwiftUI

// Owned by the conversation, not the transient SwiftUI view. Nil follows new output.
final class ChatReadingPosition {
    var top: CGFloat?

    func target(maximum: CGFloat) -> CGFloat { min(top ?? maximum, maximum) }

    func record(_ offset: CGFloat, maximum: CGFloat) {
        guard maximum > 0 else { return }
        top = maximum - offset <= 3 ? nil : max(0, offset)
    }
}

struct ChatScrollTracker: NSViewRepresentable {
    let position: ChatReadingPosition
    @Binding var following: Bool

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.position = position
        view.report = { value in if following != value { following = value } }
        return view
    }

    func updateNSView(_ view: Probe, context: Context) {}

    final class Probe: NSView {
        var position: ChatReadingPosition?
        var report: ((Bool) -> Void)?
        private var maximum: CGFloat = -1
        private var restoring = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard window != nil, let scroll = enclosingScrollView, let document = scroll.documentView else { return }
            scroll.contentView.postsBoundsChangedNotifications = true
            document.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(sync(_:)), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            center.addObserver(self, selector: #selector(sync(_:)), name: NSView.frameDidChangeNotification, object: document)
            maximum = -1
            sync(nil)
        }

        @objc private func sync(_ notification: Notification?) {
            guard !restoring, window != nil, let position, let scroll = enclosingScrollView,
                  let document = scroll.documentView else { return }
            let clip = scroll.contentView
            guard clip.bounds.height > 0 else { return }
            let limit = max(0, document.frame.height - clip.bounds.height)
            if maximum != limit {
                // The Markdown document starts at one point and grows after WebKit layout.
                maximum = limit
                restoring = true
                let top = position.target(maximum: limit)
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: document.isFlipped ? top : limit - top))
                scroll.reflectScrolledClipView(clip)
                restoring = false
            } else if notification?.name == NSView.boundsDidChangeNotification {
                position.record(document.isFlipped ? clip.bounds.minY : limit - clip.bounds.minY, maximum: limit)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, window != nil else { return }
                report?(position.top == nil)
            }
        }
    }
}
