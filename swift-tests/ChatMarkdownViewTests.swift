import AppKit
import WebKit
import SwiftUI
import XCTest
@testable import AgentWorkbench

final class ChatMarkdownViewTests: XCTestCase {
    @MainActor private final class RenderState {
        var height: CGFloat = 0
        var failed = false
    }

    @MainActor
    func testLocalMarkdownMathAndStreaming() async throws {
        let source = #"""
        ## 研究记录

        - 中文 **加粗**，公式 $x^2$ 和 \(y_1\)
        - 价格 $10 和 $20，代码 §$z$§

        | 变量 | 含义 |
        | --- | --- |
        | $n$ | 样本量 |

        \[
          \frac{1}{n}\sum_{i=1}^{n}x_i
        \]

        §§§swift
        let tex = "$x$"
        §§§

        <script>window.untrusted = true</script>
        ![外部图片](https://invalid.test/image.png)
        [本地](file:///etc/hosts) [链接](https://invalid.test/)
        $$\badcommand$$
        """#.replacingOccurrences(of: "§", with: "\u{60}")
        let page = try XCTUnwrap(ChatMarkdownView.pageURL)
        let render = RenderState()
        var rows = [ChatSnapshot.Message(role: .user, text: "**原问题**"),
                    ChatSnapshot.Message(role: .assistant, text: source)]
        @MainActor func state(_ palette: WorkbenchPalette) -> ChatMarkdownView {
            ChatMarkdownView(messages: rows, client: .codex, palette: palette, page: page,
                             height: Binding(get: { render.height }, set: { render.height = $0 }),
                             failed: Binding(get: { render.failed }, set: { render.failed = $0 }))
        }
        let initial = state(.light)
        let coordinator = initial.makeCoordinator()
        let web = initial.makePage(coordinator)
        defer { ChatMarkdownView.dismantleNSView(web, coordinator: coordinator) }
        web.frame = NSRect(x: 0, y: 0, width: 520, height: 600)
        for _ in 0..<500 where render.height == 0 && !render.failed {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(render.failed)
        XCTAssertGreaterThan(render.height, 100)
        let assertions = try await web.evaluateJavaScript(#"""
        (() => {
            const count = selector => document.querySelectorAll(selector).length;
            window.original = document.querySelector("h2");
            return [
                window.original.textContent === "研究记录",
                count("ul li") === 2 && count("tbody tr") === 1,
                count(".math-inline .katex") === 3,
                count(".math-display .katex") === 1,
                count("code.math-source") === 1,
                count("pre .katex") === 0 && count("pre code") === 1,
                count(".user strong") === 0 && count(".copy") === 2,
                !window.untrusted && count("img") === 0 && count("a[href]") === 1,
                document.querySelector("a[href]").protocol === "https:",
                document.querySelector("main").scrollWidth <= 520
            ];
        })()
        """#)
        XCTAssertEqual(assertions as? [Bool], [Bool](repeating: true, count: 10))

        let firstHeight = render.height
        rows.append(.init(role: .assistant, text: "未完成的公式 $x"))
        coordinator.update(state(.dark), in: web)
        rows[2] = .init(role: .assistant, text: "新公式 $x^2$")
        coordinator.update(state(.dark), in: web)
        let check = #"""
        window.original === document.querySelector("h2") &&
        document.querySelectorAll(".math-inline .katex").length === 4 &&
        document.documentElement.style.getPropertyValue("--text") === "#cdd6f4"
        """#
        var updated = false
        for _ in 0..<100 {
            if try await web.evaluateJavaScript(check) as? Bool == true && render.height > firstHeight {
                updated = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(updated)
        XCTAssertGreaterThan(render.height, firstHeight)
    }
}
