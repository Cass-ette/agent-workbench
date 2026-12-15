import { useLayoutEffect, useRef, useState, type ClipboardEvent } from "react";
import { invoke } from "@tauri-apps/api/core";
import { open } from "@tauri-apps/plugin-dialog";
import { FileText, Paperclip, X } from "lucide-react";
import { pngBytes } from "./TerminalClipboard";

type DraftFile = { path: string; name: string; thumbnail: string | null };
const limit = 8;
const dropEvent = "workbench-composer-files";

// One native drop listener in App routes the event to the selected tab only.
// It must never fall back to writing a quoted string to a hidden terminal.
export function dropInChat(sessionId: string, paths: string[]) {
  return !window.dispatchEvent(new CustomEvent(dropEvent, { detail: { sessionId, paths }, cancelable: true }));
}

async function preview(path: string): Promise<DraftFile> {
  const name = path.split(/[\\/]/).pop() || path;
  const src = await invoke<string | null>("chat_attachment_preview", { path });
  if (!src) return { path, name, thumbnail: null };
  const image = new Image();
  image.src = src;
  try { await image.decode(); }
  catch { throw new Error("图片无法预览，请检查文件是否损坏。"); }
  const scale = Math.min(1, 160 / Math.max(image.naturalWidth, image.naturalHeight));
  const canvas = document.createElement("canvas");
  canvas.width = Math.max(1, Math.round(image.naturalWidth * scale));
  canvas.height = Math.max(1, Math.round(image.naturalHeight * scale));
  const context = canvas.getContext("2d");
  if (!context) throw new Error("无法显示图片预览。");
  context.drawImage(image, 0, 0, canvas.width, canvas.height);
  return { path, name, thumbnail: canvas.toDataURL() };
}

export function useChatAttachments(sessionId: string, enabled: boolean, thread = sessionId) {
  const [files, setFiles] = useState<DraftFile[]>([]);
  const [error, setError] = useState("");
  const [loading, setLoading] = useState(false);
  const ticket = useRef(0);
  const importing = useRef(false);

  // A thread switch inside the same terminal invalidates any old draft.
  useLayoutEffect(() => {
    setFiles([]);
    setError("");
  }, [thread]);
  useLayoutEffect(() => {
    importing.current = false;
    setLoading(false);
    return () => { ticket.current++; };
  }, [sessionId, enabled, thread]);

  async function importFiles(select: () => Promise<(string | File)[]>) {
    if (!enabled || importing.current) return;
    const token = ticket.current;
    importing.current = true;
    setLoading(true);
    setError("");
    try {
      const selected = await select();
      if (ticket.current !== token) return;
      const additions: DraftFile[] = [];
      const paths = new Set(files.map(f => f.path.toLowerCase()));
      for (const item of selected) {
        if (ticket.current !== token) return;
        if (typeof item === "string" && paths.has(item.toLowerCase())) continue;
        if (paths.size >= limit) throw new Error("每条消息最多可添加 8 个附件。");
        let path: string;
        if (typeof item === "string") path = item;
        else {
          if (!item.type.startsWith("image/")) throw new Error("普通文件请拖入或点回形针选择。");
          const data = await pngBytes(item);
          if (ticket.current !== token) return;
          path = await invoke<string>("stage_clipboard_image", { data });
          if (ticket.current !== token) return;
        }
        paths.add(path.toLowerCase());
        additions.push(await preview(path));
      }
      if (ticket.current === token) setFiles(current => [...current, ...additions]);
    } catch (reason) {
      if (ticket.current === token) setError(reason instanceof Error ? reason.message : String(reason));
    } finally {
      if (ticket.current === token) {
        importing.current = false;
        setLoading(false);
      }
    }
  }

  useLayoutEffect(() => {
    if (!enabled) return;
    const onDrop = (event: Event) => {
      const { detail } = event as CustomEvent<{ sessionId: string; paths: string[] }>;
      if (detail.sessionId !== sessionId || importing.current) return;
      event.preventDefault();
      void importFiles(async () => detail.paths);
    };
    window.addEventListener(dropEvent, onDrop);
    return () => window.removeEventListener(dropEvent, onDrop);
  });

  function paste(event: ClipboardEvent<HTMLTextAreaElement>) {
    const transfer = event.clipboardData;
    const pasted = transfer.files?.length ? Array.from(transfer.files) :
      Array.from(transfer.items ?? []).filter(i => i.kind === "file").map(i => i.getAsFile()).filter((f): f is File => !!f);
    if (!pasted.length) return;
    event.preventDefault();
    void importFiles(async () => pasted);
  }

  function choose() {
    void importFiles(async () => {
      const selected = await open({ multiple: true, directory: false, title: "添加图片或文件" });
      return selected ?? [];
    });
  }
  const payload = files.length ? { attachments: files.map(file => file.path) } : {};
  return {
    payload, loading, paste,
    canSubmit: () => !importing.current,
    labels: files.map(file => (file.thumbnail ? "📷 " : "📎 ") + file.name),
    clear: () => { setFiles([]); setError(""); },
    button: <button type="button" className="chat-attach" onClick={choose}
      title="添加图片或文件，也可以拖入文件或粘贴截图" aria-label="添加图片或文件"
      disabled={!enabled || loading || files.length >= limit}><Paperclip size={17} /></button>,
    strip: <>
      {files.length > 0 && <ul className="chat-files" aria-label="待发送附件">
        {files.map(file => <li key={file.path} title={file.path}>
          {file.thumbnail ? <img src={file.thumbnail} alt="" /> : <FileText size={22} />}
          <span>{file.name}<small>{file.thumbnail ? "图片输入" : "文件路径"}</small></span>
          <button type="button" disabled={!enabled || loading} aria-label={"移除 " + file.name}
            onClick={() => setFiles(before => before.filter(f => f !== file))}><X size={14} /></button>
        </li>)}
      </ul>}
      {loading && <p role="status">正在准备附件…</p>}
      {error && <p role="alert">{error}</p>}
    </>,
  };
}
