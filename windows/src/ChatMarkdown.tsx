import { memo, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { invoke } from "@tauri-apps/api/core";
import { openUrl } from "@tauri-apps/plugin-opener";
import "../../Resources/ChatMarkdown/vendor/markdown-it.min.js";
import "../../Resources/ChatMarkdown/vendor/katex.min.js";
import "../../Resources/ChatMarkdown/vendor/katex.min.css";
import "../../Resources/ChatMarkdown/math.js";

interface Token {
  content: string;
  info: string;
  attrGet(key: string): string | null;
}
interface WebMatch { index: number; lastIndex: number; raw: string; url: string }
interface Markdown {
  linkify: { match(text: string): WebMatch[] | null; matchAtStart(text: string): WebMatch | null };
  normalizeLink(url: string): string;
  validateLink(url: string): boolean;
  use(plugin: (md: Markdown) => void): Markdown;
  render(source: string, env: { blocks: string[] }): string;
  utils: { escapeHtml(text: string): string };
  renderer: { rules: Record<string, (tokens: Token[], i: number, options: unknown, env: { blocks: string[] }) => string> };
}
declare global {
  interface Window {
    markdownit(options: { html: boolean; linkify: boolean; breaks: boolean }): Markdown;
    workbenchMath(md: Markdown): void;
  }
}

// Match the native transcript. Raw HTML, remote images and TeX trust are
// disabled. Keep URL navigation outside the privileged workbench WebView.
const md = window.markdownit({ html: false, linkify: true, breaks: true }).use(window.workbenchMath);
// Split bare URLs at Chinese punctuation while retaining the exact indices
// in the original text. Leave explicit Markdown destinations untouched.
const delimit = (text: string) => text.replace(/[。，：；！？、）】》」”’]/g, " ");
const match = md.linkify.match.bind(md.linkify);
const matchAtStart = md.linkify.matchAtStart.bind(md.linkify);
md.linkify.match = text => match(delimit(text));
md.linkify.matchAtStart = text => matchAtStart(delimit(text));
const validate = md.validateLink;
md.validateLink = value => /^file:\/\/\/(?!\/)/i.test(value) || validate(value);
const escapeHtml = md.utils.escapeHtml;
const rules = md.renderer.rules;
const previewType = /\.(md|mdx|markdown|txt|rst|csv)$/i;
function webLink(raw: string) {
  if (!/^https?:\/\/[^\\/\s]/i.test(raw) || raw.includes("\\") || raw.length > 16384) return false;
  try {
    const url = new URL(raw);
    return !!url.hostname && !url.username && !url.password;
  } catch { return false; }
}

// Markdown-it normalizes Unicode and backslashes in link destinations. Decode
// the path once, leaving fragments out of all filesystem requests.
function localLink(raw: string) {
  try {
    const [destination, hash = ""] = raw.split("#", 2);
    const value = destination.split("?", 1)[0];
    const path = decodeURIComponent(value.replace(/^file:\/\/\//i, "/")).replace(/\\/g, "/").replace(/^\/([a-z]:\/)/i, "$1");
    if (!path || path.startsWith("//") || /[\u0000-\u001F\u007F?]/.test(path) ||
      /:/.test(path.replace(/^[a-z]:\//i, "")) || path.split("/").includes("..")) return;
    const range = /^L(\d{1,7})(?:C\d+)?(?:-L?(\d{1,7})(?:C\d+)?)?$/i.exec(hash);
    const from = Number(range?.[1]) || 0;
    const to = Math.max(from, Number(range?.[2]) || 0);
    return { path, from, to };
  } catch { return; }
}

rules.image = (tokens, i) => escapeHtml(tokens[i].content || "[图片]");
rules.link_open = (tokens, i) => {
  const url = tokens[i].attrGet("href") ?? "";
  if (webLink(url)) {
    return '<a role="link" tabindex="0" data-url="' + escapeHtml(url) + '" title="' + escapeHtml(url) + '">';
  }
  const file = localLink(url);
  if (!file) return "<a>";
  const hint = previewType.test(file.path) ? "预览项目文件" : "在文件资源管理器中定位";
  return '<a role="link" tabindex="0" data-file="' + escapeHtml(url) + '" title="' + hint + ' · ' + escapeHtml(file.path) + '">';
};
rules.table_open = () => '<div class="chat-table"><table>';
rules.table_close = () => "</table></div>";
rules.code_block = rules.fence = (tokens, i, _, env) => {
  const { content, info } = tokens[i];
  const language = info.trim().split(/\s/)[0];
  const index = env.blocks.push(content) - 1;
  const body = language === "diff" ? content.replace(/\n$/, "").split("\n").map(line => {
    const style = line.startsWith("+") ? "insert" : line.startsWith("-") ? "delete" : "";
    return '<span class="' + style + '">' + escapeHtml(line) + "\n</span>";
  }).join("") : escapeHtml(content);
  return '<div class="chat-code"><div><span>' + escapeHtml(language) + '</span>' +
    '<button type="button" class="chat-copy" data-block="' + index + '">复制代码</button></div>' +
    "<pre>" + body + "</pre></div>";
};

// User messages keep all literal punctuation, whitespace and markup. Only
// the actual HTTP(S) spans are interactive, including after Chinese text.
export const UserMessage = memo(function UserMessage({ text }: { text: string }) {
  const [notice, setNotice] = useState("");
  const parts: ReactNode[] = [];
  let index = 0;
  const source = text.replace(/[\u3400-\u9fff](?=https?:\/\/)/gi, " ");
  for (const link of md.linkify.match(source) ?? []) {
    if (!/^https?:\/\//i.test(link.raw)) continue;
    const url = md.normalizeLink(link.url);
    if (!webLink(url)) continue;
    const open = () => {
      setNotice("");
      void openUrl(url).catch(() => setNotice("无法打开链接"));
    };
    parts.push(text.slice(index, link.index),
      <a key={link.index} role="link" tabIndex={0} title={url} onClick={open}
        onKeyDown={e => { if (e.key === "Enter" && !e.repeat) open(); }}>{text.slice(link.index, link.lastIndex)}</a>);
    index = link.lastIndex;
  }
  return <article className="chat-user" dir="auto">{parts}{text.slice(index)}
    {notice && <small role="status">{notice}</small>}</article>;
});

interface Preview {
  name: string; text: string; path: string; from: number; to: number;
}

function DocumentPreview({ file, close, reveal }: { file: Preview; close: () => void; reveal: () => void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const mark = useRef<HTMLElement>(null);
  const lines = file.text.split("\n");
  const at = file.from > 0 && file.from <= lines.length ? file.from : 0;
  useEffect(() => {
    const pane = dialog.current!;
    pane.showModal();
    mark.current?.scrollIntoView?.({ block: "center" });
    return () => pane.close();
  }, [file]);
  return <dialog className="chat-document" ref={dialog} aria-label="项目文件预览" onCancel={close}>
    <header><strong title={file.path}>{file.name}</strong>
      {at > 0 && <span>第 {at} 行</span>}
      <button type="button" onClick={reveal}>定位文件</button>
      <button type="button" onClick={close}>关闭</button>
    </header>
    <pre tabIndex={0}>{at > 0 ? <>{at > 1 && lines.slice(0, at - 1).join("\n") + "\n"}
      <mark ref={mark}>{lines.slice(at - 1, file.to).join("\n")}</mark>
      {file.to < lines.length && "\n" + lines.slice(file.to).join("\n")}</> : file.text}</pre>
  </dialog>;
}

// Keep previously rendered formulas, selection and code scroll positions while
// other messages stream. The copy handler always reads the unformatted source.
export const ChatMarkdown = memo(function ChatMarkdown({ text, sessionId }: { text: string; sessionId?: string }) {
  const [notice, setNotice] = useState("");
  const [preview, setPreview] = useState<Preview>();
  const request = useRef(0);
  const host = useRef<HTMLDivElement>(null);
  useEffect(() => () => { request.current++; }, [sessionId]);
  const { html, blocks } = useMemo(() => {
    const blocks: string[] = [];
    try { return { html: md.render(text, { blocks }), blocks }; }
    catch { return { html: null, blocks }; }
  }, [text]);
  if (html === null) return <div dir="auto">{text}</div>;
  async function openFile(file: NonNullable<ReturnType<typeof localLink>>, reveal: boolean) {
    if (!sessionId) return;
    const seq = ++request.current;
    setNotice("");
    try {
      const result = await invoke<{name: string; text: string}>("chat_file", { sessionId, path: file.path, reveal });
      if (request.current !== seq || host.current?.closest("[hidden]")) return;
      if (!reveal) setPreview({ ...file, ...result });
    } catch (e) {
      if (request.current === seq) {
        setPreview(undefined);
        setNotice(typeof e === "string" ? e : "无法查看此项目文件。");
      }
    }
  }
  function activate(node: EventTarget) {
    if (!(node instanceof Element)) return;
    const target = node.closest<HTMLElement>("a[data-url], a[data-file], button[data-block]");
    if (!target || !host.current?.contains(target)) return;
    const url = target.dataset.url;
    if (url && webLink(url)) {
      setNotice("");
      void openUrl(url).catch(() => setNotice("无法打开链接"));
    }
    if (target.dataset.file) {
      const file = localLink(target.dataset.file);
      if (file) void openFile(file, !previewType.test(file.path));
    }
    if (target.dataset.block !== undefined) {
      const code = blocks[Number(target.dataset.block)];
      if (code === undefined) return;
      void navigator.clipboard.writeText(code).then(() => {
        target.textContent = "已复制";
        window.setTimeout(() => { target.textContent = "复制代码"; }, 1500);
      }).catch(() => setNotice("请选中代码复制"));
    }
  }
  return <>
    <div ref={host} className="chat-markdown" dir="auto" dangerouslySetInnerHTML={{ __html: html }}
      onClick={event => activate(event.target)}
      onKeyDown={event => { if (event.key === "Enter" && !event.repeat && (event.target as HTMLElement).matches("a[role=link]")) activate(event.target); }} />
    {preview && <DocumentPreview file={preview} close={() => setPreview(undefined)} reveal={() => void openFile(preview, true)} />}
    {notice && <small role="status">{notice}</small>}
  </>;
});
