import { useCallback, useEffect, useRef, useState } from "react";
import { invoke, isTauri } from "@tauri-apps/api/core";

export const officialProfile = "official-codex";
type Action = "status" | "login" | "logout";
type Status = "signedIn" | "signedOut" | "unknown";

// Keep the sign-in transaction alive across client/scope switches. Only
// status checks run automatically, never the interactive login itself.
export function useOfficialCodex(visible: boolean) {
  const [status, setStatus] = useState<Status>("unknown");
  const [busy, setBusy] = useState<Action | null>(null);
  const [error, setError] = useState("");
  const pending = useRef(false);
  const run = useCallback(async (action: Action) => {
    if (pending.current || !isTauri()) return;
    if (action === "logout" && !window.confirm("退出工作台中的 ChatGPT 账号？本地历史和系统 CLI 登录保持不变。")) return;
    pending.current = true;
    setBusy(action);
    setError("");
    try {
      setStatus(await invoke<Status>("official_codex_account", { action }));
    } catch (cause) {
      setStatus("unknown");
      setError(typeof cause === "string" ? cause : "无法确认登录状态，请重新检查。");
    } finally {
      pending.current = false;
      setBusy(null);
    }
  }, []);

  useEffect(() => {
    if (visible) void run("status");
  }, [visible, run]);
  return { status, busy, error, run, ready: status === "signedIn" && !busy };
}

export function OfficialCodexField({ account, running }: {
  account: ReturnType<typeof useOfficialCodex>;
  running: boolean;
}) {
  const { status, busy, error, run } = account;
  const signedIn = status === "signedIn";
  const label = busy === "login" ? "等待浏览器登录…" : busy === "logout" ? "正在退出…"
    : busy === "status" ? "检查中…" : signedIn ? "ChatGPT 已登录"
    : status === "signedOut" ? "尚未登录 ChatGPT" : "登录状态待确认";
  return (
    <div className="field model-field">
      <label>ChatGPT 账号</label>
      <div className="official-account">
        <span role="status">{label}</span>
        <button type="button" className={signedIn ? "secondary-button" : "primary-button"}
          title={running ? "请先结束官方账号会话" : undefined} disabled={!!busy || running}
          onClick={() => void run(signedIn ? "logout" : "login")}>{signedIn ? "退出登录" : "登录 ChatGPT"}</button>
        <button type="button" className="secondary-button" disabled={!!busy} onClick={() => void run("status")}>检查登录状态</button>
      </div>
      {busy === "login" && <span className="model-load-note">请在浏览器中完成登录。关闭登录窗口可取消。</span>}
      {error && <span className="model-load-error" role="alert">{error}</span>}
    </div>
  );
}
