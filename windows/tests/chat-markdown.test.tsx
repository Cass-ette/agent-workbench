import { afterEach, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { Reply } from "../src/ChatPane";
import { UserMessage } from "../src/ChatMarkdown";
import { openUrl } from "@tauri-apps/plugin-opener";
import { invoke } from "@tauri-apps/api/core";

vi.mock("@tauri-apps/plugin-opener", () => ({ openUrl: vi.fn(async () => {}) }));
vi.mock("@tauri-apps/api/core", () => ({invoke: vi.fn()}));
afterEach(() => { cleanup(); vi.clearAllMocks(); });

it.each(["用户","助手"])("%s裸网址遇中文标点时保留后面的原文，点击仅打开网址", role => {
  const text = "请看https://example.org/info，链接。另见 https://example.org/test?lang=zh。请核对！";
  const {container}=render(role === "用户" ? <UserMessage text={text}/> : <Reply text={text}/>);
  const links = screen.getAllByRole("link");
  expect(links.map(a=>a.textContent)).toEqual(["https://example.org/info","https://example.org/test?lang=zh"]);
  expect(container.querySelector(role === "用户" ? ".chat-user" : ".chat-markdown p")?.textContent).toBe(text);
  fireEvent.click(links[0]);
  fireEvent.keyDown(links[1], { key:"Enter" });
  expect(vi.mocked(openUrl).mock.calls).toEqual([["https://example.org/info"],["https://example.org/test?lang=zh"]]);
  expect(invoke).not.toHaveBeenCalled();
});

it("用户原文的 Markdown、换行和 HTML 均按字面保留，只有 HTTP(S) 可操作", () => {
  const text = "**原文**  \n<script>bad()</script> [项目](docs/test.md) ftp://example.org/t http://example.org/示例，继续。";
  const {container}=render(<UserMessage text={text}/>);
  expect(container.querySelector(".chat-user")?.textContent).toBe(text);
  expect(container.querySelector("script,strong,[href]")).toBeNull();
  fireEvent.click(screen.getByRole("link"));
  expect(openUrl).toHaveBeenCalledWith("http://example.org/%E7%A4%BA%E4%BE%8B");
});

it("显式网页链接保留中文标点和查询参数，文件链接在解码前忽略查询参数", () => {
  render(<Reply sessionId="verified" text="[站点](https://example.org/中，文?x=1#frag) [文件](docs/a%2520b.rs?download=true#L5)" />);
  fireEvent.click(screen.getByText("站点"));
  expect(openUrl).toHaveBeenCalledWith("https://example.org/%E4%B8%AD%EF%BC%8C%E6%96%87?x=1#frag");
  fireEvent.click(screen.getByText("文件"));
  expect(invoke).toHaveBeenCalledWith("chat_file",{sessionId:"verified",path:"docs/a%20b.rs",reveal:true});
});

it("带强调、行内代码和裸网址的网页链接在阅读端打开，不触发文件操作", () => {
  render(<Reply sessionId="tab" text={'[**粗体链接**](https://example.org/item#L2) [\x60代码链接\x60](http://example.org/manual) 见 https://example.org/info。'} />);
  fireEvent.click(screen.getByText("粗体链接"));
  fireEvent.click(screen.getByText("代码链接"));
  fireEvent.keyDown(screen.getByRole("link", {name:/https:\/\/example.org\/info/}),{key:"Enter"});
  expect(vi.mocked(openUrl).mock.calls).toEqual([["https://example.org/item#L2"],["http://example.org/manual"],["https://example.org/info"]]);
  expect(invoke).not.toHaveBeenCalled();
});

it("预览中文文档只传当前会话与解码后的路径，高亮目标行且不执行内容", async () => {
  Object.defineProperties(HTMLDialogElement.prototype,{
    showModal:{configurable:true,value:function(this:HTMLDialogElement){this.open=true;}},
    close:{configurable:true,value:function(this:HTMLDialogElement){this.open=false;}},
  });
  vi.mocked(invoke).mockResolvedValueOnce({name:"草稿 1.md",text:"第一行\n第二行\n第三行\n<script>bad()</script>"});
  const {container}=render(<Reply sessionId="current" text={'[**双语义反馈草案**](<research/草稿 1.md?plain=1#L2-L3>) [定位脚本](C:/src/test.ps1#L4) [绝对](file:///C:/src/test.rs#L2)'} />);
  expect(invoke).not.toHaveBeenCalled();
  fireEvent.click(screen.getByText("双语义反馈草案"));
  const viewer=await screen.findByRole("dialog");
  expect(invoke).toHaveBeenCalledWith("chat_file",{sessionId:"current",path:"research/草稿 1.md",reveal:false});
  expect(viewer.querySelector("mark")?.textContent).toBe("第二行\n第三行");
  expect(viewer.querySelector("script")).toBeNull();
  expect(viewer.querySelector("pre")?.textContent).toBe("第一行\n第二行\n第三行\n<script>bad()</script>");
  fireEvent.click(screen.getByText("定位文件"));
  expect(invoke).toHaveBeenCalledWith("chat_file",{sessionId:"current",path:"research/草稿 1.md",reveal:true});
  fireEvent.click(screen.getByText("关闭"));
  fireEvent.click(screen.getByText("定位脚本"));
  expect(invoke).toHaveBeenCalledWith("chat_file",{sessionId:"current",path:"C:/src/test.ps1",reveal:true});
  fireEvent.click(screen.getByText("绝对"));
  expect(invoke).toHaveBeenCalledWith("chat_file",{sessionId:"current",path:"C:/src/test.rs",reveal:true});
  expect(container.querySelector("[href]")).toBeNull();
  expect(openUrl).not.toHaveBeenCalled();
});

it("忽略目录跳转、远程文件地址、自定义协议和无效网址", () => {
  const {container}=render(<Reply sessionId="tab" text={"[越界](%2E%2E/outside.txt) [共享](//server/a.md) [自定义](other:task) [网络](file://server/share/a.md) [无效](https://example.org:bad)"} />);
  expect(container.querySelector('[role="link"]')).toBeNull();
  expect(invoke).not.toHaveBeenCalled();
  expect(openUrl).not.toHaveBeenCalled();
});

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
