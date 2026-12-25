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
    func testHarnessMarkIsRasterizedAtFourTimesDisplayResolution() throws {
        let data = try XCTUnwrap(ChatMarkdownView.harnessIconPNG(for: .codex))
        let image = try XCTUnwrap(NSBitmapImageRep(data: data))
        XCTAssertEqual(image.pixelsWide, 72)
        XCTAssertEqual(image.pixelsHigh, 72)
        XCTAssertEqual(image.colorAt(x: 0, y: 0)?.alphaComponent, 0)
        let alpha = (0..<72).flatMap { y in
            (0..<72).compactMap { x in image.colorAt(x: x, y: y)?.alphaComponent }
        }
        XCTAssertGreaterThan(alpha.filter { $0 > 0.9 }.count, 1000)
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
        [**打开草案**](<ideas/草案 1.md#L2>) [其他](custom://not-allowed)
        看 https://example.org/guide，了解详情。
        $$\badcommand$$
        """#.replacingOccurrences(of: "§", with: "\u{60}")
        let page = try XCTUnwrap(ChatMarkdownView.pageURL)
        let render = RenderState()
        var rows = [ChatSnapshot.Message(role: .user, text: "**原问题** 见https://example.org/notes。"),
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
        // Check the mask the browser actually painted. CSS custom property
        // serialization varies between WebKit releases.
        let maskScript = #"""
            const element = document.querySelector(".assistant .mark");
            const css = getComputedStyle(element);
            const source = css.maskImage || css.webkitMaskImage;
            if (!source || !source.startsWith("url(")) return "missing mask: " + source;
            const image = new Image();
            image.src = source.slice(4, -1).trim().replace(/^["']|["']$/g, "");
            if (!image.src.startsWith("data:image/png;base64,")) return "unexpected image scheme";
            await image.decode();
            return [image.naturalWidth, image.naturalHeight, element.offsetWidth, element.offsetHeight].join(",");
            """#
        let mask: String = try await withCheckedThrowingContinuation { continuation in
            web.callAsyncJavaScript(maskScript, arguments: [:], in: nil, in: .page) { result in
                continuation.resume(with: result.map { $0 as? String ?? "no image dimensions" })
            }
        }
        XCTAssertEqual(mask, "72,72,18,18")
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
                !window.untrusted && count("img") === 0 && count("a[href]") === 3,
                document.querySelector("a[href]").protocol === "https:",
                document.querySelector(".user a").getAttribute("href") === "https://example.org/notes",
                count("a[href='https://example.org/guide']") === 1,
                count(".chat-link[role=link]") === 2 && !document.querySelector("[href^='file:']"),
                document.querySelector("a[role=link] strong").parentElement.title === "ideas/草案 1.md",
                getComputedStyle(window.original).color === "rgb(174, 70, 12)",
                getComputedStyle(document.querySelector(".markdown strong")).color === "rgb(210, 15, 57)",
                getComputedStyle(document.querySelector("a strong")).color === "rgb(24, 89, 216)",
                document.querySelector("main").scrollWidth <= 520
            ];
        })()
        """#)
        XCTAssertEqual(assertions as? [Bool], [Bool](repeating: true, count: 17))

        let firstHeight = render.height
        rows.append(.init(role: .assistant, text: "未完成的公式 $x"))
        coordinator.update(state(.dark), in: web)
        rows[2] = .init(role: .assistant, text: "新公式 $x^2$")
        coordinator.update(state(.dark), in: web)
        let check = #"""
        window.original === document.querySelector("h2") &&
        getComputedStyle(window.original).color === "rgb(250, 179, 135)" &&
        getComputedStyle(document.querySelector(".markdown strong")).color === "rgb(243, 139, 168)" &&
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

    @MainActor
    func testScrollableLongConversationRendersEveryMessageCompletely() async throws {
        let page = try XCTUnwrap(ChatMarkdownView.pageURL)
        let render = RenderState()
        let rows: [ChatSnapshot.Message] = (0..<34).map { i in
            ChatSnapshot.Message(role: i.isMultiple(of: 2) ? .user : .assistant, text: "第 \(i + 1) 条消息内容")
        }
        let view = ChatMarkdownView(messages: rows, client: .codex, palette: .dark, page: page,
                                    height: Binding(get: { render.height }, set: { render.height = $0 }),
                                    failed: Binding(get: { render.failed }, set: { render.failed = $0 }),
                                    scrollable: true)
        let coordinator = view.makeCoordinator()
        let web = view.makePage(coordinator)
        defer { ChatMarkdownView.dismantleNSView(web, coordinator: coordinator) }
        web.frame = NSRect(x: 0, y: 0, width: 520, height: 480)
        var renderedCount = 0
        for _ in 0..<250 where renderedCount < 34 && !render.failed {
            if let value = try? await web.evaluateJavaScript("document.querySelectorAll('#messages > article').length") as? Int {
                renderedCount = value
            }
            if renderedCount < 34 { try await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertFalse(render.failed)
        XCTAssertEqual(renderedCount, 34)
        let firstText = try await web.evaluateJavaScript("document.querySelector('#messages > article:first-child').textContent") as? String
        let lastText = try await web.evaluateJavaScript("document.querySelector('#messages > article:last-child').textContent") as? String
        XCTAssertTrue(firstText?.contains("第 1 条消息内容") == true)
        XCTAssertTrue(lastText?.contains("第 34 条消息内容") == true)
    }
}
