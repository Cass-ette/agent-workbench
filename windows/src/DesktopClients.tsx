import { useEffect, useRef, useState } from "react";
import { Channel, invoke } from "@tauri-apps/api/core";

const names = { codex: "OpenAI Codex", claude: "Anthropic Claude Code", agy: "Google Antigravity" };
interface Client {
  id: keyof typeof names;
  path?: string;
  source: "missing" | "managed" | "system";
  version?: string;
  target: string;
  size: number;
  newer: boolean;
  installable: boolean;
}

const stages = {
  waiting: "等待安装", checking: "检查本机版本…", connecting: "正在连接官方源…",
  downloading: "下载中", verifying: "校验 SHA-512…", unpacking: "准备安装文件…",
  validating: "验证客户端版本…", activating: "启用新版本…", ready: "已就绪",
};
interface Progress {
  stage: keyof typeof stages;
  received?: number;
  attempt?: number;
  error?: string;
}
const mb = (bytes: number) => (bytes / 1_000_000).toFixed(1);

function InstallProgress({ row, step }: { row: Client; step: Progress }) {
  const { stage, received = 0, attempt = 1, error } = step;
  const transfer = stage === "downloading" || (stage === "connecting" && received > 0);
  const active = !error && stage !== "waiting" && stage !== "ready";
  return <div className="client-progress" data-stage={error ? "failed" : stage}>
    <span>{error && "安装失败 · "}{attempt > 1 && `重试 ${attempt - 1}/2 · `}
      {stage === "connecting" && received ? "正在续传…" : stage === "unpacking" && row.id !== "agy" ? "解压安装包…" : stages[stage]}
      {transfer && ` ${Math.floor(100 * received / row.size)}% · ${mb(received)} / ${mb(row.size)} MB`}
      {error && ` · ${error}`}</span>
    {active && <progress aria-label={`${names[row.id]} 安装进度`} max={row.size} value={transfer ? received : undefined} />}
  </div>;
}

export function DesktopClients({ busy, setBusy, disabled }: {
  busy: boolean; setBusy: (busy: boolean) => void; disabled: boolean;
}) {
  const [rows, setRows] = useState<Client[]>([]);
  const [selected, setSelected] = useState<string[]>([]);
  const [status, setStatus] = useState("");
  const [steps, setSteps] = useState<Record<string, Progress>>({});
  const [checking, setChecking] = useState(false);
  const [confirming, setConfirming] = useState(false);
  const installing = useRef(false);
  const choices = rows.filter(row => row.installable && selected.includes(row.id));
  const blocked = checking || busy || disabled;
  const retry = choices.length > 0 && choices.every(row => steps[row.id]?.error);

  async function refresh() {
    setChecking(true);
    setSelected([]);
    setSteps({});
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
    setSteps(old => ({ ...old, ...Object.fromEntries(choices.map(item => [item.id, { stage: "waiting" }])) }));
    let failed = 0;
    try {
      for (const [index, item] of choices.entries()) {
        const { id } = item;
        setStatus(`正在安装 ${names[id]}（${index + 1}/${choices.length}）`);
        const progress = new Channel<Progress>();
        let active = true;
        const update = (step: Progress) => setSteps(old => ({ ...old, [id]: step }));
        update({ stage: "checking" });
        progress.onmessage = step => { if (active) update(step); };
        try {
          const updated = await invoke<Client>("install_desktop_client", { id, progress });
          setRows(old => old.map(row => row.id === id ? updated : row));
          setSelected(old => old.filter(value => value !== id));
          update({ stage: "ready" });
        } catch (error) {
          failed++;
          setSteps(old => ({ ...old, [id]: { ...old[id], error: String(error) } }));
        } finally { active = false; }
      }
      setStatus(failed ? "安装失败的客户端可单独勾选重试。" : "");
    } finally { installing.current = false; setBusy(false); }
  }

  return <section className="desktop-clients" aria-label="本机客户端">
    <div><strong>本机客户端</strong>
      <button className="secondary-button" disabled={blocked} onClick={() => void refresh()}>刷新状态</button></div>
    <p>勾选需要的客户端，工作台会从官方来源下载并校验。系统安装的版本请通过原渠道更新。</p>
    {checking && <p>正在检查本机版本…</p>}
    {rows.map(row => <section key={row.id}>
      <label>
        <input type="checkbox" disabled={blocked || confirming || !row.installable}
          aria-label={names[row.id]} checked={selected.includes(row.id)}
          onChange={event => setSelected(event.target.checked ? [...selected, row.id] : selected.filter(id => id !== row.id))} />
        <span>{names[row.id]}{row.path && <small title={row.path}>{row.path}</small>}</span>
        <span>{row.source === "missing" ? "未安装 · " + row.target :
          (row.source === "managed" ? "工作台管理" : "系统安装") + " · " + (row.version || "版本未知")
          + (row.newer ? " · 可更新至 " + row.target : "")}{row.installable && ` · ${mb(row.size)} MB`}</span>
      </label>
      {steps[row.id] && <InstallProgress row={row} step={steps[row.id]} />}
    </section>)}
    {status && <p role="status">{status}</p>}
    {confirming ? <>
      <p>确认下载 {choices.map(row => names[row.id] + " " + row.target).join("、")}？共 {mb(choices.reduce((sum, row) => sum + row.size, 0))} MB。完成后供新会话使用，现有任务继续运行。仍需登录或配置自己的调用 Key。</p>
      <div><button className="primary-button" disabled={blocked} onClick={() => void install()}>确认下载</button>
        <button className="secondary-button" onClick={() => setConfirming(false)}>取消</button></div>
    </> : <div><small>仅供工作台使用，不修改系统 PATH。</small>
      <button className="primary-button" disabled={blocked || !choices.length} onClick={() => setConfirming(true)}>{retry ? "重试所选" : "安装或更新所选"}{choices.length ? " (" + choices.length + ")" : ""}</button>
    </div>}
  </section>;
}
