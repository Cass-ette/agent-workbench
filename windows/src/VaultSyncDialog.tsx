import { useEffect, useMemo, useState } from "react";
import type { FormEvent } from "react";
import { invoke } from "@tauri-apps/api/core";
import { openUrl } from "@tauri-apps/plugin-opener";
import qrcode from "qrcode-generator";
import {
  Check,
  Cloud,
  Copy,
  Download,
  ExternalLink,
  KeyRound,
  LogOut,
  QrCode,
  RefreshCw,
  ShieldCheck,
  Terminal,
  Upload,
  X,
} from "lucide-react";

export interface VaultSyncStatus {
  connected: boolean;
  provider: string;
  github_login: string;
  gist_id: string;
  webdav_url: string;
  webdav_user: string;
  allow_insecure_lan: boolean;
  has_passphrase: boolean;
  last_synced_at: number;
  last_sync_summary: string;
  local_profile_count: number;
  local_route_count: number;
}

interface SyncActionResult {
  status: VaultSyncStatus;
  message: string;
}

interface PairingCodeResponse {
  code: string;
  has_passphrase: boolean;
}

type ConnectTab = "github" | "webdav" | "pairing";

const GITHUB_TOKEN_URL =
  "https://github.com/settings/tokens/new?description=Agent%20Workbench%20Sync&scopes=gist";

function renderQrDataUrl(payload: string): { url: string; size: number } | null {
  if (!payload || payload.length > 2600) return null;
  try {
    const qr = qrcode(0, "M");
    qr.addData(payload);
    qr.make();
    const modules = qr.getModuleCount() + 8;
    const size = modules * Math.min(3, Math.max(2, Math.floor(240 / modules)));
    return { url: qr.createDataURL(5), size };
  } catch {
    return null;
  }
}

export function VaultSyncDialog({
  onClose,
  onSynced,
}: {
  onClose: () => void;
  onSynced: (status: VaultSyncStatus, message: string) => void;
}) {
  const [status, setStatus] = useState<VaultSyncStatus | null>(null);
  const [tab, setTab] = useState<ConnectTab>("github");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [feedback, setFeedback] = useState("");

  // GitHub form
  const [ghToken, setGhToken] = useState("");
  const [passphrase, setPassphrase] = useState("");
  const [confirmPassphrase, setConfirmPassphrase] = useState("");

  // WebDAV form
  const [davUrl, setDavUrl] = useState("");
  const [davUser, setDavUser] = useState("");
  const [davPassword, setDavPassword] = useState("");
  const [allowLan, setAllowLan] = useState(false);

  // Pairing import
  const [pairingInput, setPairingInput] = useState("");
  const [pairingPassphrase, setPairingPassphrase] = useState("");

  // Pairing export
  const [pairingOpen, setPairingOpen] = useState(false);
  const [includePassInPairing, setIncludePassInPairing] = useState(true);
  const [pairingOut, setPairingOut] = useState<PairingCodeResponse | null>(null);
  const [copiedCode, setCopiedCode] = useState(false);

  // Offline backup
  const [backupOpen, setBackupOpen] = useState(false);
  const [backupPass, setBackupPass] = useState("");
  const [importJson, setImportJson] = useState("");
  const [exportedJson, setExportedJson] = useState("");

  useEffect(() => {
    let active = true;
    invoke<VaultSyncStatus>("vault_sync_status")
      .then((s) => {
        if (active) setStatus(s);
      })
      .catch((cause) => {
        if (active) setError(String(cause));
      });
    return () => {
      active = false;
    };
  }, []);

  const qr = useMemo(
    () => (pairingOut?.code ? renderQrDataUrl(pairingOut.code) : null),
    [pairingOut?.code],
  );

  async function readLocalGh() {
    setError("");
    setFeedback("");
    try {
      const token = await invoke<string>("vault_sync_read_gh_token");
      setGhToken(token);
      setFeedback("已从本机 gh CLI 读取登录 Token。");
    } catch (cause) {
      setError(String(cause));
    }
  }

  async function connectGitHub(event: FormEvent) {
    event.preventDefault();
    setError("");
    setFeedback("");
    if (confirmPassphrase && passphrase !== confirmPassphrase) {
      setError("两次输入的同步口令不一致");
      return;
    }
    setBusy(true);
    try {
      const result = await invoke<SyncActionResult>("vault_sync_connect_github", {
        request: { token: ghToken.trim(), passphrase: passphrase.trim() },
      });
      setStatus(result.status);
      setGhToken("");
      setPassphrase("");
      setConfirmPassphrase("");
      setFeedback(result.message);
      onSynced(result.status, result.message);
    } catch (cause) {
      setError(String(cause));
    } finally {
      setBusy(false);
    }
  }

  async function connectWebDav(event: FormEvent) {
    event.preventDefault();
    setError("");
    setFeedback("");
    if (confirmPassphrase && passphrase !== confirmPassphrase) {
      setError("两次输入的同步口令不一致");
      return;
    }
    setBusy(true);
    try {
      const result = await invoke<SyncActionResult>("vault_sync_connect_webdav", {
        request: {
          url: davUrl.trim(),
          username: davUser.trim(),
          password: davPassword.trim(),
          passphrase: passphrase.trim(),
          allow_insecure_lan: allowLan,
        },
      });
      setStatus(result.status);
      setDavPassword("");
      setPassphrase("");
      setConfirmPassphrase("");
      setFeedback(result.message);
      onSynced(result.status, result.message);
    } catch (cause) {
      setError(String(cause));
    } finally {
      setBusy(false);
    }
  }

  async function applyPairing(event: FormEvent) {
    event.preventDefault();
    setError("");
    setFeedback("");
    setBusy(true);
    try {
      const result = await invoke<SyncActionResult>("vault_sync_apply_pairing_code", {
        code: pairingInput.trim(),
        passphrase: pairingPassphrase.trim() || null,
      });
      setStatus(result.status);
      setPairingInput("");
      setPairingPassphrase("");
      setFeedback(result.message);
      onSynced(result.status, result.message);
    } catch (cause) {
      setError(String(cause));
    } finally {
      setBusy(false);
    }
  }

  async function syncNow(direction: "merge" | "push" | "pull") {
    if (
      direction === "pull" &&
      !window.confirm("拉取覆盖会用远端保险库替换本机的调用配置与路由方案，确定继续？")
    ) {
      return;
    }
    if (
      direction === "push" &&
      !window.confirm("推送覆盖会用本机配置替换远端保险库内容，确定继续？")
    ) {
      return;
    }
    setError("");
    setFeedback("");
    setBusy(true);
    try {
      const result = await invoke<SyncActionResult>("vault_sync_now", {
        direction,
        passphrase: null,
      });
      setStatus(result.status);
      setFeedback(result.message);
      onSynced(result.status, result.message);
    } catch (cause) {
      setError(String(cause));
    } finally {
      setBusy(false);
    }
  }

  async function disconnect() {
    if (!window.confirm("退出多端同步？本机已保存的调用配置、Key 和路由方案会完整保留。")) return;
    setError("");
    setFeedback("");
    setBusy(true);
    try {
      const next = await invoke<VaultSyncStatus>("vault_sync_disconnect");
      setStatus(next);
      setPairingOut(null);
      setPairingOpen(false);
      setFeedback("已退出多端同步，本机配置与 Key 已保留。");
      onSynced(next, "已退出多端同步。");
    } catch (cause) {
      setError(String(cause));
    } finally {
      setBusy(false);
    }
  }

  async function generatePairing() {
    setError("");
    try {
      const resp = await invoke<PairingCodeResponse>("vault_sync_pairing_code", {
        includePassphrase: includePassInPairing,
      });
      setPairingOut(resp);
      setPairingOpen(true);
      setCopiedCode(false);
    } catch (cause) {
      setError(String(cause));
    }
  }

  async function copyPairingCode() {
    if (!pairingOut?.code) return;
    try {
      await navigator.clipboard.writeText(pairingOut.code);
      setCopiedCode(true);
      setTimeout(() => setCopiedCode(false), 1800);
    } catch {
      setError("复制失败，请手动选中同步码复制。");
    }
  }

  async function exportOffline() {
    setError("");
    setFeedback("");
    setBusy(true);
    try {
      const jsonText = await invoke<string>("vault_sync_export_encrypted", {
        passphrase: backupPass.trim(),
      });
      setExportedJson(jsonText);
      const blob = new Blob([jsonText], { type: "application/json" });
      const url = URL.createObjectURL(blob);
      const link = document.createElement("a");
      link.href = url;
      link.download = `agent-workbench-vault-${new Date().toISOString().slice(0, 10)}.awbvault`;
      link.click();
      URL.revokeObjectURL(url);
      setFeedback("已导出端到端加密备份文件（.awbvault）。");
    } catch (cause) {
      setError(String(cause));
    } finally {
      setBusy(false);
    }
  }

  async function importOffline(mode: "merge" | "pull") {
    setError("");
    setFeedback("");
    setBusy(true);
    try {
      const result = await invoke<SyncActionResult>("vault_sync_import_encrypted", {
        envelopeJson: importJson.trim(),
        passphrase: backupPass.trim(),
        mode,
      });
      setStatus(result.status);
      setImportJson("");
      setFeedback(result.message);
      onSynced(result.status, result.message);
    } catch (cause) {
      setError(String(cause));
    } finally {
      setBusy(false);
    }
  }

  return (
    <div
      className="dialog-backdrop"
      role="presentation"
      onMouseDown={(e) => e.target === e.currentTarget && !busy && onClose()}
      onKeyDown={(e) => {
        if (e.key === "Escape" && !busy) onClose();
      }}
    >
      <section className="profile-dialog vault-sync-dialog" role="dialog" aria-modal="true" aria-label="多端加密同步">
        <div className="dialog-header">
          <div className="dialog-icon"><Cloud size={18} /></div>
          <div>
            <h2>多端加密同步</h2>
            <p>跨 macOS / Windows / Android 同步 API 配置、Key 与积木路由。</p>
          </div>
          <button type="button" className="icon-button" title="关闭" onClick={onClose} disabled={busy}>
            <X size={17} />
          </button>
        </div>

        {status?.connected ? (
          <div className="vault-connected-stack">
            <div className="vault-account-card">
              <div className="vault-account-meta">
                <span className="status-dot" />
                <div>
                  <strong>
                    {status.provider === "github_gist"
                      ? `@${status.github_login} · GitHub 私有 Gist`
                      : `WebDAV · ${status.webdav_url}`}
                  </strong>
                  <small>
                    本机 {status.local_profile_count} 个调用配置 · {status.local_route_count} 个路由方案
                    {status.last_synced_at > 0
                      ? ` · 上次同步 ${new Date(status.last_synced_at * 1000).toLocaleString()}`
                      : ""}
                  </small>
                </div>
              </div>
              <button type="button" className="secondary-button vault-logout-btn" disabled={busy} onClick={() => void disconnect()}>
                <LogOut size={13} />退出登录
              </button>
            </div>

            {status.last_sync_summary && <div className="vault-summary-note">{status.last_sync_summary}</div>}

            <div className="vault-action-row">
              <button type="button" className="primary-button" disabled={busy} onClick={() => void syncNow("merge")}>
                <RefreshCw size={14} className={busy ? "spinning" : ""} />立即同步（智能合并）
              </button>
              <button type="button" className="secondary-button" disabled={busy} onClick={() => void syncNow("push")}>
                <Upload size={13} />推送覆盖远端
              </button>
              <button type="button" className="secondary-button" disabled={busy} onClick={() => void syncNow("pull")}>
                <Download size={13} />拉取覆盖本机
              </button>
            </div>

            <div className="vault-section-card">
              <div className="vault-section-head">
                <strong><QrCode size={14} /> 同步到其他设备（Mac / Windows / Android）</strong>
                <button type="button" className="secondary-button" disabled={busy} onClick={() => void generatePairing()}>
                  {pairingOpen ? "刷新同步码" : "生成二维码"}
                </button>
              </div>
              <label className="vault-checkbox">
                <input
                  type="checkbox"
                  checked={includePassInPairing}
                  onChange={(e) => {
                    setIncludePassInPairing(e.target.checked);
                    setPairingOut(null);
                  }}
                />
                <span>同步码中包含加密口令（另一台设备扫码即用，请勿截图分享给他人）</span>
              </label>
              {pairingOpen && pairingOut && (
                <div className="vault-pairing-box">
                  {qr && (
                    <img
                      src={qr.url}
                      width={qr.size}
                      height={qr.size}
                      alt="多端同步二维码"
                      className="vault-qr-img"
                    />
                  )}
                  <div className="vault-pairing-copy">
                    <small>在 Android「调用配置 → 多端同步」直接扫码，或在 Mac / Windows 粘贴此同步码：</small>
                    <code className="vault-code-preview">{pairingOut.code}</code>
                    <button type="button" className="secondary-button" onClick={() => void copyPairingCode()}>
                      {copiedCode ? <><Check size={13} />已复制同步码</> : <><Copy size={13} />复制同步码</>}
                    </button>
                  </div>
                </div>
              )}
            </div>
          </div>
        ) : (
          <>
            <div className="segmented-control vault-tabs" role="tablist" aria-label="选择同步方式">
              <button type="button" role="tab" aria-pressed={tab === "github"} aria-selected={tab === "github"} onClick={() => { setTab("github"); setError(""); }}>
                GitHub 登录（推荐）
              </button>
              <button type="button" role="tab" aria-pressed={tab === "pairing"} aria-selected={tab === "pairing"} onClick={() => { setTab("pairing"); setError(""); }}>
                粘贴同步码
              </button>
              <button type="button" role="tab" aria-pressed={tab === "webdav"} aria-selected={tab === "webdav"} onClick={() => { setTab("webdav"); setError(""); }}>
                WebDAV / 自建
              </button>
            </div>

            {tab === "github" && (
              <form className="vault-form" onSubmit={connectGitHub}>
                <div className="vault-quick-links">
                  <button
                    type="button"
                    className="secondary-button"
                    onClick={() => void openUrl(GITHUB_TOKEN_URL).catch(() => window.open(GITHUB_TOKEN_URL, "_blank"))}
                  >
                    <ExternalLink size={13} />一键打开 GitHub 创建 gist Token
                  </button>
                  <button type="button" className="secondary-button" onClick={() => void readLocalGh()}>
                    <Terminal size={13} />从本机 gh 读取
                  </button>
                </div>
                <label className="dialog-field">
                  GitHub Token（仅需 gist 权限）
                  <input
                    type="password"
                    autoComplete="off"
                    placeholder="ghp_... 或 github_pat_..."
                    value={ghToken}
                    onChange={(e) => setGhToken(e.target.value)}
                    required
                  />
                </label>
                <label className="dialog-field">
                  端到端同步口令（用于本机加密 API Key，至少 6 位）
                  <input
                    type="password"
                    autoComplete="new-password"
                    placeholder="请记住此口令，其他设备需使用同一口令解密"
                    value={passphrase}
                    onChange={(e) => setPassphrase(e.target.value)}
                    minLength={6}
                    required
                  />
                </label>
                <label className="dialog-field">
                  确认口令（可选，首次创建建议复核）
                  <input
                    type="password"
                    autoComplete="new-password"
                    placeholder="再次输入以防输错"
                    value={confirmPassphrase}
                    onChange={(e) => setConfirmPassphrase(e.target.value)}
                  />
                </label>
                <div className="dialog-actions">
                  <button type="button" className="secondary-button" onClick={onClose} disabled={busy}>取消</button>
                  <button type="submit" className="primary-button" disabled={busy || !ghToken.trim() || passphrase.trim().length < 6}>
                    {busy ? "正在登录并同步…" : "登录并同步"}
                  </button>
                </div>
              </form>
            )}

            {tab === "pairing" && (
              <form className="vault-form" onSubmit={applyPairing}>
                <label className="dialog-field">
                  粘贴来自 Mac / Windows / Android 的同步码
                  <textarea
                    rows={3}
                    placeholder="awb-sync://v1/..."
                    value={pairingInput}
                    onChange={(e) => setPairingInput(e.target.value)}
                    required
                  />
                </label>
                <label className="dialog-field">
                  端到端同步口令（若同步码已包含口令可留空）
                  <input
                    type="password"
                    autoComplete="off"
                    placeholder="可留空"
                    value={pairingPassphrase}
                    onChange={(e) => setPairingPassphrase(e.target.value)}
                  />
                </label>
                <div className="dialog-actions">
                  <button type="button" className="secondary-button" onClick={onClose} disabled={busy}>取消</button>
                  <button type="submit" className="primary-button" disabled={busy || !pairingInput.trim()}>
                    {busy ? "正在接入…" : "接入并同步"}
                  </button>
                </div>
              </form>
            )}

            {tab === "webdav" && (
              <form className="vault-form" onSubmit={connectWebDav}>
                <label className="dialog-field">
                  WebDAV / HTTPS 单文件地址
                  <input
                    type="url"
                    placeholder="https://nas.example.com/dav/agent-workbench-vault.json"
                    value={davUrl}
                    onChange={(e) => setDavUrl(e.target.value)}
                    required
                  />
                </label>
                <div className="vault-two-col">
                  <label className="dialog-field">
                    用户名（可选，留空用 Bearer）
                    <input value={davUser} onChange={(e) => setDavUser(e.target.value)} placeholder="可留空" />
                  </label>
                  <label className="dialog-field">
                    密码 / Bearer Token（可选）
                    <input type="password" value={davPassword} onChange={(e) => setDavPassword(e.target.value)} placeholder="可留空" />
                  </label>
                </div>
                <label className="vault-checkbox">
                  <input type="checkbox" checked={allowLan} onChange={(e) => setAllowLan(e.target.checked)} />
                  <span>允许可信局域网 HTTP（数据仍经 AES-256-GCM 端到端加密）</span>
                </label>
                <label className="dialog-field">
                  端到端同步口令（至少 6 位）
                  <input
                    type="password"
                    autoComplete="new-password"
                    value={passphrase}
                    onChange={(e) => setPassphrase(e.target.value)}
                    minLength={6}
                    required
                  />
                </label>
                <div className="dialog-actions">
                  <button type="button" className="secondary-button" onClick={onClose} disabled={busy}>取消</button>
                  <button type="submit" className="primary-button" disabled={busy || !davUrl.trim() || passphrase.trim().length < 6}>
                    {busy ? "正在连接并同步…" : "连接并同步"}
                  </button>
                </div>
              </form>
            )}
          </>
        )}

        <details className="vault-backup-details" open={backupOpen} onToggle={(e) => setBackupOpen((e.currentTarget as HTMLDetailsElement).open)}>
          <summary><KeyRound size={13} /> 离线加密备份导出 / 导入（.awbvault）</summary>
          <div className="vault-backup-body">
            <label className="dialog-field">
              备份口令（至少 6 位）
              <input
                type="password"
                value={backupPass}
                onChange={(e) => setBackupPass(e.target.value)}
                placeholder="用于加密导出或解密导入"
              />
            </label>
            <div className="vault-action-row">
              <button type="button" className="secondary-button" disabled={busy || backupPass.trim().length < 6} onClick={() => void exportOffline()}>
                <Download size={13} />导出加密文件
              </button>
              <label className="secondary-button vault-file-label">
                <Upload size={13} />选择 .awbvault 文件
                <input
                  type="file"
                  accept=".awbvault,.json"
                  hidden
                  onChange={(e) => {
                    const file = e.target.files?.[0];
                    if (!file) return;
                    void file.text().then(setImportJson);
                  }}
                />
              </label>
            </div>
            {exportedJson && <small className="vault-summary-note">已生成加密密文（{exportedJson.length} 字节）。</small>}
            {importJson && (
              <div className="vault-action-row">
                <button type="button" className="primary-button" disabled={busy || backupPass.trim().length < 6} onClick={() => void importOffline("merge")}>
                  合并导入本机
                </button>
                <button type="button" className="secondary-button" disabled={busy || backupPass.trim().length < 6} onClick={() => void importOffline("pull")}>
                  覆盖导入本机
                </button>
              </div>
            )}
          </div>
        </details>

        {error && <div className="dialog-error" role="alert">{error}</div>}
        {feedback && <div className="vault-feedback" role="status">{feedback}</div>}

        <div className="dialog-security">
          <ShieldCheck size={14} />
          PBKDF2 (600k) + AES-256-GCM 本地端到端加密。口令保存在系统凭据管理器永不上传，远端仅存密文；不同步聊天记录与本地路径。
        </div>
      </section>
    </div>
  );
}
