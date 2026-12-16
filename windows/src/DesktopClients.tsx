import { useEffect, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";

const names = { codex: "OpenAI Codex", claude: "Anthropic Claude Code", agy: "Google Antigravity" };
interface Client {
  id: keyof typeof names;
  path?: string;
  source: "missing" | "managed" | "system";
  version?: string;
  target: string;
  newer: boolean;
  installable: boolean;
}

export function DesktopClients({ busy, setBusy, disabled }: {
  busy: boolean; setBusy: (busy: boolean) => void; disabled: boolean;
}) {
  const [rows, setRows] = useState<Client[]>([]);
  const [selected, setSelected] = useState<string[]>([]);
  const [status, setStatus] = useState("");
  const [checking, setChecking] = useState(false);
  const [confirming, setConfirming] = useState(false);
  const installing = useRef(false);
  const choices = rows.filter(row => row.installable && selected.includes(row.id));
  const blocked = checking || busy || disabled;

  async function refresh() {
    setChecking(true);
    setSelected([]);
    setStatus("");
    setConfirming(false);
    try {
      const result = await invoke<Client[]>("desktop_clients");
      setRows(Array.isArray(result) ? result : []);
    } catch (error) {
      setRows([]);
      setStatus(String(error));
    } finally { setChecking(false); }
  }
  useEffect(() => { void refresh(); }, []);

  async function install() {
    if (blocked || !confirming || installing.current || !choices.length) return;
    installing.current = true;
    setBusy(true);
    setConfirming(false);
    const results: string[] = [];
    try {
      for (const [index, item] of choices.entries()) {
        const name = names[item.id];
        setStatus("正在下载并校验 " + name + "…（" + (index + 1) + "/" + choices.length + "）");
        try {
          const updated = await invoke<Client>("install_desktop_client", { id: item.id });
          setRows(old => old.map(row => row.id === item.id ? updated : row));
          setSelected(old => old.filter(id => id !== item.id));
          results.push(name + " 已就绪");
        } catch (error) { results.push(name + " · " + String(error)); }
      }
      setStatus(results.join("\n"));
    } finally { installing.current = false; setBusy(false); }
  }

  return <section className="desktop-clients" aria-label="本机客户端">
    <div><strong>本机客户端</strong>
      <button className="secondary-button" disabled={blocked} onClick={() => void refresh()}>刷新状态</button></div>
    <p>勾选需要的客户端，工作台会从官方来源下载并校验。系统安装的版本请通过原渠道更新。</p>
    {checking && <p>正在检查本机版本…</p>}
    {rows.map(row => <label key={row.id}>
      <input type="checkbox" disabled={blocked || confirming || !row.installable}
        aria-label={names[row.id]} checked={selected.includes(row.id)}
        onChange={event => setSelected(event.target.checked ? [...selected, row.id] : selected.filter(id => id !== row.id))} />
      <span>{names[row.id]}{row.path && <small title={row.path}>{row.path}</small>}</span>
      <span>{row.source === "missing" ? "未安装 · 可安装 " + row.target :
        (row.source === "managed" ? "工作台管理" : "系统安装") + " · " + (row.version || "版本未知")
        + (row.newer ? " · 可更新至 " + row.target : "")}</span>
    </label>)}
    {busy && <progress aria-label="准备客户端" />}
    {status && <p role="status">{status}</p>}
    {confirming ? <>
      <p>确认下载 {choices.map(row => names[row.id] + " " + row.target).join("、")}？可能需要数百 MB。完成后供新会话使用，现有任务继续运行。仍需登录或配置自己的调用 Key。</p>
      <div><button className="primary-button" disabled={blocked} onClick={() => void install()}>确认下载</button>
        <button className="secondary-button" onClick={() => setConfirming(false)}>取消</button></div>
    </> : <div><small>仅供工作台使用，不修改系统 PATH。</small>
      <button className="primary-button" disabled={blocked || !choices.length} onClick={() => setConfirming(true)}>安装或更新所选{choices.length ? " (" + choices.length + ")" : ""}</button>
    </div>}
  </section>;
}
