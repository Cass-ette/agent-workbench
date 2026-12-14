import { afterEach, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { Reply } from "../src/ChatPane";
import { openUrl } from "@tauri-apps/plugin-opener";

vi.mock("@tauri-apps/plugin-opener", () => ({ openUrl: vi.fn(async () => {}) }));
afterEach(() => { cleanup(); vi.clearAllMocks(); });

it("助手消息离线渲染 Markdown、表格、行内与独立 TeX，金额、行内代码和无效公式保留原文", () => {
  const { container } = render(<Reply text={String.raw`## 标题

- **加粗**
- 预算 $12.50，公式 $x^2$，另有 \(a_1\)

> 引用

| 列名 | 结果 |
| --- | --- |
| 一 | 二 |

$$
\frac{1}{2}
$$

\begin{aligned}
a &= b
\end{aligned}

$\notarealcommand{x}$
` + "\n\n`$a$`"} />);
  expect(screen.getByRole("heading", { name: "标题" })).toBeTruthy();
  expect(container.querySelector("li strong")?.textContent).toBe("加粗");
  expect(container.querySelector("blockquote")?.textContent).toContain("引用");
  expect(container.querySelector(".chat-table td")?.textContent).toBe("一");
  expect(container.querySelectorAll(".math-inline .katex")).toHaveLength(2);
  expect(container.querySelectorAll(".math-display .katex")).toHaveLength(2);
  expect(container.textContent).toContain("预算 $12.50");
  expect(container.querySelector(".math-source")?.textContent).toBe("$\\notarealcommand{x}$");
  expect(screen.getByText("$a$").tagName).toBe("CODE");
});

it("禁用原始 HTML、远程图片及 TeX 网络指令，仅显式打开网页", () => {
  const { container } = render(<Reply text={'<script>bad()</script> <img src=x onerror=bad()> ![图](https://invalid.test/img) [打开](https://example.org/) [目录](file:///dir) [其他](custom://foo) $\\includegraphics{https://invalid.test/x}$'} />);
  expect(container.querySelector(".chat-markdown img, script, [onerror], [href]")).toBeNull();
  expect(container.querySelectorAll("[data-url]")).toHaveLength(1);
  expect(openUrl).not.toHaveBeenCalled();
  fireEvent.click(screen.getByText("打开"));
  expect(openUrl).toHaveBeenCalledWith("https://example.org/");
});

it("流式围栏不展开公式，复制保留代码和回复原文", async () => {
  const writeText = vi.fn(async () => {});
  Object.defineProperty(navigator, "clipboard", { configurable: true, value: { writeText } });
  const code = "+$x$\n-<img>";
  const original = "```diff\n" + code;
  const { container, rerender } = render(<Reply text={original} />);
  expect(container.querySelector(".insert")?.textContent).toBe("+$x$\n");
  expect(container.querySelector(".delete")?.textContent).toBe("-<img>\n");
  expect(container.querySelector(".katex")).toBeNull();
  fireEvent.click(screen.getByText("复制代码"));
  await screen.findByText("已复制");
  expect(writeText).toHaveBeenCalledWith(code);
  fireEvent.click(screen.getByTitle("复制"));
  await screen.findByLabelText("已复制");
  expect(writeText).toHaveBeenCalledWith(original);
  rerender(<Reply text={original + "\n```\n\n$a+b$"} />);
  expect(container.querySelectorAll(".katex")).toHaveLength(1);
});
