import { useEffect, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { openUrl } from "@tauri-apps/plugin-opener";
import { readAgentPermissions } from "./AgentPermissions";

interface ConnectionInfo {
  name: string;
  user: string;
  addresses: string[];
  host_key: string;
  remember: boolean;
}
interface RelayStatus {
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
  const [relayMode, setRelayMode] = useState(true);
  const [relayRunning, setRelayRunning] = useState(false);
  const [relayStatus, setRelayStatus] = useState<RelayStatus>();
  async function readInfo() {
    try {
      const result = await invoke<ConnectionInfo>("ssh_connection_info");
      setInfo(result);
      if (!host) setHost(result.addresses[0] ?? "");
      setStatus("");
    } catch (error) {
      setStatus(String(error));
    }
  }
  useEffect(() => {
    setStatus("");
    if (relayMode) return;
    void readInfo();
    void invoke<{config: {remote_enabled: boolean}}>("load_app_state").then(state => setEnabled(state.config.remote_enabled));
  }, [relayMode]);
  async function setRemote(value: boolean) {
    try {
      await invoke("set_remote_enabled", { enabled: value, permissions: readAgentPermissions() });
      setEnabled(value);
      setStatus(value ? "手机接续已启用，请保持电脑和工作台运行。" : "已关闭手机接续，电脑终端继续运行。");
    } catch (error) { setStatus(String(error)); }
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

  async function copyCode() {
    if (!info) return;
    const address = host.trim().replace(/^\[|\]$/g, "");
    if (!/^(?:[A-Za-z0-9][A-Za-z0-9._-]{0,252}|[0-9a-f:]*:[0-9a-f:]+)$/i.test(address)
        || !/^\d+$/.test(port) || Number(port) < 1 || Number(port) > 65535) {
      setStatus("请填写有效的地址和端口。");
      return;
    }
    const code = JSON.stringify({
      name: info.name, host: address, user: info.user, port: Number(port),
      host_key: info.host_key, platform: "windows", remember: info.remember,
    });
    try {
      await invoke("set_remote_discovery_port", { port: Number(port) });
      await navigator.clipboard.writeText("workbench-ssh-v1:" + btoa(String.fromCharCode(...new TextEncoder().encode(code))));
      setStatus("已复制。到手机工作台的「运行环境 → 添加电脑」粘贴。");
    } catch {
      setStatus("无法写入剪贴板。");
    }
  }

  return <div className="dialog-backdrop" onKeyDown={(event) => { if (event.key === "Escape") close(); }}>
    <section className="profile-dialog" role="dialog" aria-modal="true" aria-label="手机连接这台电脑">
      <h2>手机连接这台电脑</h2>
      <div className="dialog-actions">
        <button className={relayMode ? "primary-button" : "secondary-button"} onClick={() => setRelayMode(true)}>Remote Control</button>
        <button className={!relayMode ? "primary-button" : "secondary-button"} onClick={() => setRelayMode(false)}>局域网 SSH</button>
      </div>
      {relayMode ? <>
        <p>手机浏览器跨网接续，无需开启 SSH。保持电脑唤醒、工作台运行。退出工作台后自动关闭。</p>
        <label><input type="checkbox" checked={relayRunning} onChange={e => void control(e.target.checked ? "start" : "stop")} />开启 Remote Control</label>
        {relayStatus && <>
          <p role="status">{relayStatus.online ? `已连接 · ${relayStatus.origin}` : "正在连接中继…"}</p>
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
        <label><input type="checkbox" checked={enabled} onChange={e => void setRemote(e.target.checked)} />允许通过 SSH 接续电脑工作台</label>
        <p>Android 原生连接限同一局域网。复制内容可能被跨设备剪贴板同步。</p>
      {info && <>
        <label className="dialog-field">局域网地址
          <input list="ssh-addresses" value={host} onChange={(event) => setHost(event.target.value)} />
          <datalist id="ssh-addresses">{info.addresses.map((address) => <option key={address} value={address} />)}</datalist>
        </label>
        <label className="dialog-field">SSH 端口<input value={port} onChange={(event) => setPort(event.target.value)} /></label>
        <p>账号 {info.user}。请填写手机与电脑所在局域网的地址。</p>
        {!info.remember && <p>Windows 管理员账号通过密码登录。普通账号支持记住此手机。</p>}
      </>}
      </>}
      {status && <p role="status">{status}</p>}
      <div className="dialog-actions">
        <button className="secondary-button" onClick={close}>关闭</button>
        {!relayMode && !info && <button className="secondary-button" onClick={() => void readInfo()}>重新读取</button>}
        {!relayMode && <button className="primary-button" disabled={!info} onClick={() => void copyCode()}>复制连接码</button>}
      </div>
    </section>
  </div>;
}
