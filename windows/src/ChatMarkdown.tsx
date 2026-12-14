import { memo, useMemo, useState } from "react";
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
interface Markdown {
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
const escapeHtml = md.utils.escapeHtml;
const rules = md.renderer.rules;
rules.image = (tokens, i) => escapeHtml(tokens[i].content || "[图片]");
rules.link_open = (tokens, i) => {
  const url = tokens[i].attrGet("href") ?? "";
  return /^https?:\/\//i.test(url) ? '<a role="link" tabindex="0" data-url="' + escapeHtml(url) + '">' : "<a>";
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

// Keep previously rendered formulas, selection and code scroll positions while
// other messages stream. The copy handler always reads the unformatted source.
export const ChatMarkdown = memo(function ChatMarkdown({ text }: { text: string }) {
  const [notice, setNotice] = useState("");
  const { html, blocks } = useMemo(() => {
    const blocks: string[] = [];
    try { return { html: md.render(text, { blocks }), blocks }; }
    catch { return { html: null, blocks }; }
  }, [text]);
  if (html === null) return <div dir="auto">{text}</div>;
  function activate(target: EventTarget) {
    if (!(target instanceof HTMLElement)) return;
    const url = target.dataset.url;
    if (url && /^https?:\/\//i.test(url)) {
      void openUrl(url).catch(() => setNotice("无法打开链接"));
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
    <div className="chat-markdown" dir="auto" dangerouslySetInnerHTML={{ __html: html }}
      onClick={event => activate(event.target)}
      onKeyDown={event => { if (event.key === "Enter" && !event.repeat && (event.target as HTMLElement).dataset.url) activate(event.target); }} />
    {notice && <small role="status">{notice}</small>}
  </>;
});
