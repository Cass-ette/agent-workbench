import { readFileSync } from "node:fs";
import { JSDOM } from "jsdom";
import { render, cleanup } from "@testing-library/react";
import { expect, it, afterEach } from "vitest";
import { ChatMarkdown } from "../src/ChatMarkdown";

afterEach(cleanup);

// Run the same scientific response through the Windows React component and
// the Android WebView entry point, which loads the Mac transcript renderer.
it("三端中文科研回复共用相同的 Markdown、TeX 与源码边界", () => {
  const source = String.raw`## 样本均值

预算 $12.50，$x_i$ 表示第 \(i\) 个观测值。

| 变量 | 含义 |
| --- | --- |
| $n$ | 样本量 |

\[
\bar{x}=\frac{1}{n}\sum_{i=1}^{n} x_i
\]

$$\sigma^2 = E[X^2]-E[X]^2$$

$\BadCommand{a}$` + "\n\n```python\nprint('$x_i$')\n```";
  const mobile = "../android/app/src/main/assets/ChatMarkdown/";
  const page = new JSDOM(readFileSync(mobile + "mobile.html", "utf8"), { runScripts: "outside-only" });
  try {
    const host = page.window;
    host.ResizeObserver = class { observe() {} };
    host.scrollTo = () => {};
    for (const script of host.document.scripts) {
      const path = script.getAttribute("src");
      host.eval(readFileSync((path === "mobile.js" ? mobile : "../Resources/ChatMarkdown/") + path, "utf8"));
    }
    expect(host.patchChat({ messages: [{ role: "assistant", text: source }], keep: 0, colors: {}, title: "Codex" })).toBe(true);
    const desktop = render(<ChatMarkdown text={source} />).container;
    for (const root of [desktop, host.document]) {
      expect(root.querySelector("h2")?.textContent).toBe("样本均值");
      expect(root.querySelector("p")?.textContent).toContain("预算 $12.50");
      expect(root.querySelectorAll(".math-inline .katex")).toHaveLength(3);
      expect(root.querySelectorAll(".math-display .katex")).toHaveLength(2);
      expect(root.querySelector("table .katex")).toBeTruthy();
      expect(root.querySelector("pre")?.textContent).toBe("print('$x_i$')\n");
      expect(root.querySelector(".math-source")?.textContent).toBe("$\\BadCommand{a}$");
    }
    const formulas = (root: ParentNode) => Array.from(root.querySelectorAll("annotation"), n => n.textContent);
    expect(formulas(host.document)).toEqual(formulas(desktop));
    let copied = "";
    host.document.execCommand = (command: string) => {
      const copy = new host.Event(command, { cancelable: true });
      Object.assign(copy, { clipboardData: { setData: (_: string, text: string) => { copied = text; } } });
      host.document.dispatchEvent(copy);
      return true;
    };
    host.webkit.messageHandlers.transcript.postMessage({ copy: source });
    expect(copied).toBe(source);
  } finally {
    page.window.close();
  }
});

it('Android 恢复阅读位置后不跟随新内容，点回到最新后重新跟随', () => {
  const page = new JSDOM('', { runScripts: 'outside-only' });
  try {
    const host = page.window;
    const offsets: number[] = [];
    host.scrollTo = (_x: number, y: number) => { offsets.push(y); };
    host.updateChat = () => {};
    Object.defineProperty(host.document.documentElement, 'scrollHeight', { value: 1800 });
    host.eval(readFileSync('../android/app/src/main/assets/ChatMarkdown/mobile.js', 'utf8'));
    host.patchChat({ restoreTop: 230 });
    host.patchChat({});
    host.dispatchEvent(new host.Event('resize'));
    expect(offsets).toEqual([230]);
    host.followChat();
    host.patchChat({});
    expect(offsets).toEqual([230, 1800, 1800]);
  } finally { page.window.close(); }
});
