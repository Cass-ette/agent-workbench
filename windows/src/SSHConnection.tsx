import { useEffect, useMemo, useRef, useState } from "react";
import qrcode from "qrcode-generator";
import { invoke } from "@tauri-apps/api/core";
import { openUrl } from "@tauri-apps/plugin-opener";
import { readAgentPermissions } from "./AgentPermissions";

interface ConnectionInfo {
  name: string;
  user: string;
  addresses: string[];
  host_key: string;
  fingerprint: string;
  remember: boolean;
}
interface BridgeState { running: boolean; alias?: string; route?: string | null }
type Mode = "lan" | "bridge" | "relay";

export function sshPairing(info: ConnectionInfo, host: string, port: string, route?: string) {
  if (route !== undefined && !/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/.test(route)) return;
  if (!/^ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43}$/.test(info.host_key)) return;
  const address = route ? "127.0.0.1" : host.trim().replace(/^\[|\]$/g, "");
  const number = route ? 22 : Number(port);
  if (!/^(?:[A-Za-z0-9][A-Za-z0-9._-]{0,252}|[0-9a-f:]*:[0-9a-f:]+)$/i.test(address)
      || (!route && !/^\d+$/.test(port)) || number < 1 || number > 65535) return;
  const body = JSON.stringify({
    name: info.name, host: address, user: info.user, port: number,
    host_key: info.host_key, platform: "windows", remember: info.remember, route,
  });
  const payload = (route ? "workbench-jump-v1:" : "workbench-ssh-v1:") +
    btoa(String.fromCharCode(...new TextEncoder().encode(body)));
  if (payload.length > 2048) return;
  const fingerprint = info.fingerprint.slice(0, 16);
  try {
    const image = qrcode(0, "M");
    image.addData(payload);
    image.make();
    const modules = image.getModuleCount() + 8; // Four quiet modules on each side.
    const size = modules * Math.min(3, Math.max(2, Math.floor(280 / modules)));
    return { payload, image: image.createDataURL(6), size, fingerprint };
  } catch {
    return { payload, image: "", size: 0, fingerprint };
  }
}
interface RelayStatus {
  phone?: { enrolled?: string; candidate?: string };
  origin: string;
  hostId: string;
  online: boolean;
  qr: string;
  temporary: boolean;
  pending: string[];
  devices: { id: string; mode: string }[];
}

export function SSHConnection({ close }: { close: () => void }) {
  const [info, setInfo] = useState<ConnectionInfo>();
  const [host, setHost] = useState("");
  const [port, setPort] = useState("22");
  const [status, setStatus] = useState("");
  const [enabled, setEnabled] = useState(false);
  const [mode, setMode] = useState<Mode>("lan");
  const relayMode = mode === "relay";
  const [alias, setAlias] = useState("");
  const [bridge, setBridge] = useState<BridgeState>({ running: false });
  const [updating, setUpdating] = useState(false);
  const [savedPort, setSavedPort] = useState(22);
  const revision = useRef(0);
  const [relayRunning, setRelayRunning] = useState(false);
  const [relayStatus, setRelayStatus] = useState<RelayStatus>();
  async function readInfo() {
    try {
      const result = await invoke<ConnectionInfo>("ssh_connection_info");
      setInfo(result);
      setHost(current => current || result.addresses[0] || "");
      setStatus("");
    } catch (error) {
      setStatus(String(error));
    }
  }
  useEffect(() => {
    let active = true;
    void readInfo();
    void invoke<{config: {remote_enabled: boolean; remote_ssh_port: number}}>("load_app_state").then(({ config }) => {
      if (!active) return;
      setEnabled(config.remote_enabled);
      setSavedPort(config.remote_ssh_port || 22);
      setPort(String(config.remote_ssh_port || 22));
    }).catch(() => { if (active) setStatus("无法读取 SSH 设置。"); });
    return () => { active = false; };
  }, []);
  useEffect(() => {
    if (mode !== "bridge" || !enabled || updating) return;
    let active = true;
    let timer: number;
    const refresh = async () => {
      const request = revision.current;
      try {
        const next = await invoke<BridgeState>("ssh_bridge", { action: "status" });
        if (!active || request !== revision.current) return;
        if (bridge.running && !next.running) setStatus("中转已断开。请检查免交互登录、套接字转发权限和 nc -U。");
        setBridge(next);
        if (next.running && next.alias) setAlias(next.alias);
      } catch {
        if (active && request === revision.current) {
          setBridge({ running: false });
          setStatus("无法读取 SSH 中转状态。");
        }
      }
      if (active) timer = window.setTimeout(refresh, 1000);
    };
    void refresh();
    return () => { active = false; window.clearTimeout(timer); };
  }, [mode, enabled, updating, bridge.running]);

  async function toggleBridge() {
    revision.current++;
    setUpdating(true);
    setStatus("");
    try {
      setBridge(await invoke<BridgeState>("ssh_bridge", { action: bridge.running ? "stop" : "start", alias: alias.trim() }));
    } catch (error) { setStatus(String(error)); }
    finally { setUpdating(false); }
  }
  async function setRemote(value: boolean) {
    revision.current++;
    setUpdating(true);
    try {
      await invoke("set_remote_enabled", { enabled: value, permissions: readAgentPermissions() });
      setEnabled(value);
      if (!value) setBridge({ running: false });
      setStatus(value ? "手机接续已启用，请保持电脑和工作台运行。" : "已关闭手机接续，电脑终端继续运行。");
    } catch (error) { setStatus(String(error)); }
    finally { setUpdating(false); }
  }
  async function control(action: string, id?: string) {
    try {
      const result = await invoke<{ running: boolean; status?: RelayStatus }>("remote_control", { action, id });
      setRelayRunning(result.running);
      setRelayStatus(result.status);
      setStatus(action === "stop" ? "已关闭 Remote Control。" : "");
    } catch (error) { setStatus(String(error)); }
  }
  useEffect(() => {
    if (!relayMode) return;
    let active = true;
    const refresh = () => invoke<{ running: boolean; status?: RelayStatus }>("remote_control", { action: "status" })
      .then(value => { if (active) {
        if (relayRunning && !value.running) setStatus("接续程序已退出，请检查 host.json 与中继配置。");
        setRelayRunning(value.running);
        setRelayStatus(value.status);
      } })
      .catch(() => { if (active) setStatus("无法读取接续状态，请重新打开手机连接。"); });
    void refresh();
    const timer = window.setInterval(refresh, 1000);
    return () => { active = false; window.clearInterval(timer); };
  }, [relayMode, relayRunning]);

  const pairing = useMemo(() => {
    if (!info || mode === "relay" || updating) return;
    if (mode === "bridge") {
      if (!enabled || !bridge.running || !bridge.route) return;
      return sshPairing(info, "", "", bridge.route);
    }
    return sshPairing(info, host, port);
  }, [info, mode, enabled, bridge.running, bridge.route, host, port, updating]);
  useEffect(() => {
    if (!pairing || mode !== "lan" || !enabled || Number(port) === savedPort) return;
    const timer = window.setTimeout(() => {
      void invoke("set_remote_discovery_port", { port: Number(port) })
        .then(() => setSavedPort(Number(port)))
        .catch(() => setStatus("自动发现端口未更新，仍可扫码连接。"));
    }, 500);
    return () => window.clearTimeout(timer);
  }, [pairing, mode, enabled, port, savedPort]);

  async function copyCode() {
    if (!pairing) return;
    try {
      await navigator.clipboard.writeText(pairing.payload);
      setStatus("已复制。到手机工作台的「运行环境 → 添加电脑」粘贴。");
    } catch {
      setStatus("无法写入剪贴板。");
    }
  }

  return <div className="dialog-backdrop" onKeyDown={(event) => { if (event.key === "Escape") close(); }}>
    <section className="profile-dialog ssh-dialog" role="dialog" aria-modal="true" aria-label="手机连接这台电脑">
      <h2>手机连接这台电脑</h2>
      <div className="dialog-actions">
        {(["lan", "bridge", "relay"] as const).map(key => <button key={key}
          className={mode === key ? "primary-button" : "secondary-button"} disabled={updating}
          onClick={() => { if (key === mode) return; setMode(key); setStatus(""); if (key === "bridge") setBridge({ running: false }); }}>
          {{ lan: "局域网 SSH", bridge: "SSH 中转", relay: "浏览器 Remote Control" }[key]}
        </button>)}
      </div>
      {relayMode ? <>
        <p>手机浏览器跨网接续，无需开启 SSH。保持电脑唤醒、工作台运行。退出工作台后自动关闭。</p>
        <label><input type="checkbox" checked={relayRunning} onChange={e => void control(e.target.checked ? "start" : "stop")} />开启 Remote Control</label>
        {relayStatus && <>
          <p role="status">{relayStatus.online ? `已连接 · ${relayStatus.origin}` : "正在连接中继…"}</p>
          {relayStatus.phone && (relayStatus.phone.enrolled ? <div className="relay-device">
            <span>手机验证器</span><code>{relayStatus.phone.enrolled}</code>
            <button className="secondary-button" onClick={() => void control("phone-remove", relayStatus.phone?.enrolled)}>解除绑定</button>
          </div> : relayStatus.phone.candidate ? <>
            <small>请与本人手机核对以下指纹。绑定后，该手机可以批准新浏览器查看或接管任务。</small>
            <div className="relay-device"><code>{relayStatus.phone.candidate}</code>
              <button className="secondary-button" onClick={() => void control("phone-reject", relayStatus.phone?.candidate)}>拒绝</button>
              <button className="primary-button" onClick={() => void control("phone-accept", relayStatus.phone?.candidate)}>绑定验证器</button>
            </div>
          </> : <small>可选：Android 通过 SSH 连接本机后，在「手机验证器」申请绑定。</small>)}
          {relayStatus.online && <div className="relay-pairing">
            {relayStatus.qr && <img width="180" height="180" alt="Remote Control 配对二维码" src={`data:image/gif;base64,${relayStatus.qr}`} />}
            <div><p>用手机相机扫码，在系统浏览器打开。</p><p>{relayStatus.temporary ? "二维码单次有效，2 分钟后过期。请勿分享。" : "在手机完成通行密钥或单点登录。"}</p>
              <small>电脑指纹 <code>{relayStatus.hostId}</code></small>
              {relayStatus.temporary && <button className="secondary-button" onClick={() => void control("invite")}>刷新二维码</button>}</div>
          </div>}
          {!!relayStatus.pending.length && <p>核对手机上的两个指纹。一致后再授权，允许接管可操作终端和审批。</p>}
          {relayStatus.pending.map(id => <div className="relay-device" key={id}>
            <code>{id}</code>
            <button className="secondary-button" onClick={() => void control("view", id)}>只读</button>
            <button className="primary-button" onClick={() => void control("control", id)}>允许接管</button>
            <button className="secondary-button" onClick={() => void control("revoke", id)}>拒绝</button>
          </div>)}
          {relayStatus.devices.map(({ id, mode }) => <div className="relay-device" key={id}>
            <code>{id}</code><span>{mode === "view" ? "只读" : "允许接管"}</span>
            <button className="secondary-button" onClick={() => void control("revoke", id)}>撤销</button>
          </div>)}
        </>}
        <button className="secondary-button" onClick={() => void openUrl("https://github.com/Cass-ette/agent-workbench/tree/main/relay").catch(() => setStatus("请打开项目 relay 目录查看个人中继设置。"))}>个人中继配置与安全说明</button>
      </> : <>
        <p>在 Windows 可选功能中安装 OpenSSH 服务器，然后启动 sshd 服务。</p>
        <label><input type="checkbox" disabled={updating} checked={enabled} onChange={e => void setRemote(e.target.checked)} />允许通过 SSH 接续电脑工作台</label>
      {mode === "bridge" ? <>
        <label className="dialog-field">中转服务器（本机 SSH 别名）
          <input value={alias} placeholder="如 lab" disabled={bridge.running || updating} onChange={e => setAlias(e.target.value)} />
        </label>
        <small>本机 sshd 使用 22 端口。中转需支持 Unix 套接字转发和 nc -U。先验证免交互登录；该服务器账号可连接本机 SSH 登录入口。</small>
        <button className="secondary-button" disabled={updating || (!bridge.running && (!enabled || !info || !alias.trim()))}
          onClick={() => void toggleBridge()}>{bridge.running ? "停止中转" : "启动 SSH 中转"}</button>
        {bridge.running && <small>{bridge.route ? "已连接，二维码仅在本次中转期间有效。" : "正在连接中转服务器…"}</small>}
      </> : info && <>
        <label className="dialog-field">局域网地址
          <input list="ssh-addresses" value={host} onChange={(event) => { setHost(event.target.value); setStatus(""); }} />
          <datalist id="ssh-addresses">{info.addresses.map((address) => <option key={address} value={address} />)}</datalist>
        </label>
        <label className="dialog-field">SSH 端口<input value={port} onChange={(event) => { setPort(event.target.value); setStatus(""); }} /></label>
        {!pairing && !updating && <small>请填写有效的局域网地址和 SSH 端口。</small>}
      </>}
      {info && <small>账号 {info.user}。{!info.remember && "Windows 管理员账号通过密码登录。"}</small>}
      {enabled && pairing && <div className="relay-pairing">
        {pairing.image ? <img className="ssh-qr" src={pairing.image} width={pairing.size} height={pairing.size} alt="SSH 配对二维码" />
          : <small>二维码生成失败，仍可复制连接码。</small>}
        <div><strong>用 Android 工作台扫码</strong><p>运行环境 → 扫码连接</p>
          <small>电脑指纹 <code>{pairing.fingerprint}</code></small>
          <p>核对后在手机上登录 SSH，无需 HTTPS。请勿分享连接码。</p>
        </div>
      </div>}
      </>}
      {status && <p role="status">{status}</p>}
      <div className="dialog-actions">
        <button className="secondary-button" onClick={close}>关闭</button>
        {!relayMode && !info && <button className="secondary-button" onClick={() => void readInfo()}>重新读取</button>}
        {!relayMode && <button className="primary-button" disabled={!pairing} onClick={() => void copyCode()}>复制连接码</button>}
      </div>
    </section>
  </div>;
}
