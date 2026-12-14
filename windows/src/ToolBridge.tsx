import { useEffect, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { open } from "@tauri-apps/plugin-dialog";
import { FolderOpen, Puzzle } from "lucide-react";
import { ClientPicker, type ClientKind } from "./ClientPicker";

interface Item { id: string; name: string; kind: string; enabled: boolean; command?: string }
interface Settings { config: string; screen: boolean; items: Item[] }

export function ToolBridge({ close, initialClient = "codex" }: { close: () => void; initialClient?: ClientKind }) {
  const dialog = useRef<HTMLElement>(null);
  useEffect(() => {
    const previous = document.activeElement as HTMLElement | null;
    dialog.current?.focus();
    return () => { previous?.focus(); };
  }, []);

  const [client, setClient] = useState<ClientKind>(initialClient);
  // Keep separate drafts only while this dialog is open. Confirmation always
  // belongs to the visible client and is cleared on any change.
  const [drafts, setDrafts] = useState<Partial<Record<ClientKind, Settings>>>({});
  const draft = drafts[client];
  const [message, setMessage] = useState("");
  const [confirmed, setConfirmed] = useState(false);
  const [busy, setBusy] = useState(false);
  const [loadAttempt, setLoadAttempt] = useState(0);
  const plugin = client === "agy" ? "Antigravity" : "Claude";

  useEffect(() => {
    if (draft) return;
    let active = true;
    void invoke<Settings>("tools_get", { client })
      .then(value => { if (active) setDrafts(previous => ({ ...previous, [client]: value })); })
      .catch(error => { if (active) setMessage(String(error)); });
    return () => { active = false; };
  }, [client, draft, loadAttempt]);

  function edit(value: Settings) {
    setDrafts(previous => ({ ...previous, [client]: value }));
    setConfirmed(false);
    setMessage("");
  }

  async function importDirectory(kind: "skill" | "plugin") {
    if (busy || !draft) return;
    setBusy(true);
    try {
      const title = kind === "skill" ? "选择包含 SKILL.md 的目录" : client === "agy"
        ? "选择包含 Antigravity 插件清单的目录" : "选择包含 .claude-plugin/plugin.json 的目录";
      const path = await open({ directory: true, multiple: false, title });
      if (typeof path !== "string") return;
      const value = await invoke<Settings>("tools_import", { client, path, kind });
      const known = new Map(draft.items.map(item => [item.id, item]));
      const added = value.items.some(item => !known.has(item.id));
      const items = value.items.map(item => known.get(item.id) ?? { ...item, enabled: false });
      edit({ ...draft, items });
      setMessage(added ? "已复制到私有目录，默认停用。勾选后保存才能加载。" : "这个组件已在列表中。");
    } catch (error) { setMessage(String(error)); } finally { setBusy(false); }
  }

  async function save() {
    if (!draft || busy || !confirmed) return;
    const { config, screen, items } = draft;
    const disabled = items.filter(item => !item.enabled).map(item => item.id);
    setBusy(true);
    try {
      edit(await invoke<Settings>("tools_save", { client, config, screen, disabled }));
      setMessage("已保存。下次新建、恢复或创建分支时生效。");
    } catch (error) { setMessage(String(error)); } finally { setBusy(false); }
  }

  return <div className="dialog-backdrop"><section ref={dialog} tabIndex={-1} className="profile-dialog tools-dialog" role="dialog" aria-modal="true" aria-label="工具与插件" onKeyDown={event => {
    if (event.key === "Escape" && !busy) { event.preventDefault(); close(); }
    if (event.key !== "Tab") return;
    const fields = Array.from(event.currentTarget.querySelectorAll<HTMLElement>("button, textarea, input")).filter(field => !field.matches(":disabled"));
    const first = fields[0], last = fields[fields.length - 1];
    if (!first) { event.preventDefault(); event.currentTarget.focus(); }
    else if (event.shiftKey && (document.activeElement === first || document.activeElement === event.currentTarget)) { event.preventDefault(); last?.focus(); }
    else if (!event.shiftKey && (document.activeElement === last || document.activeElement === event.currentTarget)) { event.preventDefault(); first.focus(); }
  }}>
    <div className="dialog-header">
      <span className="dialog-icon"><Puzzle size={18} /></span>
      <div><h2>工具与插件</h2><p>为每个客户端单独保存。系统 CLI 和运行中的会话保持原样。</p></div>
    </div>
    <ClientPicker client={client} showNames disabled={busy} select={next => {
      if (next === client) return;
      setConfirmed(false); setMessage(""); setClient(next);
    }} />
    {draft ? <div className="tools-scroll" key={client}><fieldset disabled={busy}>
      <label className="field">MCP 服务 JSON
        <textarea aria-label="MCP 服务 JSON" rows={6} spellCheck={false} value={draft.config}
          onChange={event => edit({ ...draft, config: event.target.value })} />
      </label>
      <p>{client === "agy" ? "本机服务填 command，可附 args 和 env。HTTP 服务填 url 或 serverUrl，可附 headers。"
        : "支持 mcpServers 和 mcp_servers。本机服务填 command 和 args，HTTP 服务填 url。凭据优先使用环境变量。"}</p>
      <label><input type="checkbox" checked={draft.screen} onChange={event => edit({ ...draft, screen: event.target.checked })} />启用本机屏幕读取</label>
      <p>调用时会把主屏幕截图发给所选模型和网关，请确认模型支持图片。仅限已解锁的桌面，无法读取 UAC 安全桌面，也不会点击或输入。</p>
      <div className="tools-import">
        <button className="secondary-button" onClick={() => void importDirectory("skill")}><FolderOpen size={15} />导入技能目录</button>
        {client !== "codex" && <button className="secondary-button" onClick={() => void importDirectory("plugin")}><FolderOpen size={15} />导入 {plugin} 插件目录</button>}
      </div>
      {draft.items.map(item => <label key={item.id}>
        <input type="checkbox" checked={item.enabled} onChange={event => edit({
          ...draft, items: draft.items.map(row => row.id === item.id ? { ...row, enabled: event.target.checked } : row),
        })} />
        <span>{item.name} · {item.kind === "skill" ? "技能" : plugin + " 插件"}
          {client === "claude" && item.command && <small> · 调用 /{item.command}</small>}
        </span>
      </label>)}
      <p>{client === "agy" ? "插件目录须含 .antigravity-plugin/plugin.json、.gemini-plugin/plugin.json 或 plugin.json。"
        : client === "claude" ? "Claude 插件可能包含 hooks 和启动程序。最小模式可用的能力由 CLI 决定。"
        : "Codex 支持独立技能和 MCP。桌面宿主专属插件无法直接迁入。"}
        导入只复制到工作台私有目录，默认停用。</p>
    </fieldset></div> : message ? <button className="secondary-button" onClick={() => {
      setMessage(""); setLoadAttempt(attempt => attempt + 1);
    }}>重新加载</button> : <p role="status">正在读取工具设置…</p>}
    {message && <p role="status">{message}</p>}
    {draft && <label><input type="checkbox" disabled={busy} checked={confirmed} onChange={event => setConfirmed(event.target.checked)} />我已核对服务程序、地址和组件，允许后续工作台会话加载它们。</label>}
    <div className="dialog-actions">
      <button className="secondary-button" onClick={close} disabled={busy}>关闭</button>
      <button className="primary-button" disabled={!draft || busy || !confirmed} onClick={() => void save()}>保存工具设置</button>
    </div>
  </section></div>;
}
