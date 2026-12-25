import { useCallback, useEffect, useState } from "react";
import type { FormEvent } from "react";
import { invoke, isTauri } from "@tauri-apps/api/core";
import { Check, Copy, FileDiff, FolderGit2, GitBranch, Plus, RefreshCw, RotateCcw, Trash2, X } from "lucide-react";

export interface GitFileChange {
  path: string;
  status: string;
  staged: boolean;
  added: number;
  removed: number;
}

export interface GitStatusSnapshot {
  is_repo: boolean;
  root: string;
  branch: string;
  is_worktree: boolean;
  files: GitFileChange[];
  total_added: number;
  total_removed: number;
  truncated: boolean;
}

export interface GitFileDiff {
  path: string;
  diff: string;
  truncated: boolean;
  binary: boolean;
}

export interface GitWorktree {
  path: string;
  branch: string;
  head: string;
  is_main: boolean;
  is_current: boolean;
  dirty: boolean;
}

const statusMark: Record<string, string> = {
  modified: "M",
  added: "A",
  deleted: "D",
  renamed: "R",
  untracked: "U",
  conflict: "!",
};

export function useGitStatus(workspace: string | undefined, enabled: boolean) {
  const [status, setStatus] = useState<GitStatusSnapshot | null>(null);
  const [loading, setLoading] = useState(false);

  const refresh = useCallback(async () => {
    if (!enabled || !workspace || !isTauri()) {
      setStatus(null);
      return;
    }
    setLoading(true);
    try {
      const next = await invoke<GitStatusSnapshot>("git_workspace_status", { workspace });
      setStatus(next?.is_repo ? next : null);
    } catch {
      setStatus(null);
    } finally {
      setLoading(false);
    }
  }, [workspace, enabled]);

  useEffect(() => {
    void refresh();
    if (!enabled || !workspace || !isTauri()) return;
    const onFocus = () => { void refresh(); };
    window.addEventListener("focus", onFocus);
    return () => window.removeEventListener("focus", onFocus);
  }, [refresh, enabled, workspace]);

  return { status, loading, refresh };
}

export function DiffDrawer({
  workspace,
  status,
  loading,
  onRefresh,
  onClose,
  onUseWorkspace,
}: {
  workspace: string;
  status: GitStatusSnapshot | null;
  loading: boolean;
  onRefresh: () => Promise<void>;
  onClose: () => void;
  onUseWorkspace: (path: string) => void;
}) {
  const [tab, setTab] = useState<"changes" | "worktrees">("changes");
  const [selectedPath, setSelectedPath] = useState("");
  const [diffData, setDiffData] = useState<GitFileDiff | null>(null);
  const [diffLoading, setDiffLoading] = useState(false);
  const [diffError, setDiffError] = useState("");
  const [copiedPath, setCopiedPath] = useState("");
  const [reverting, setReverting] = useState(false);
  const [worktrees, setWorktrees] = useState<GitWorktree[]>([]);
  const [wtLoading, setWtLoading] = useState(false);
  const [wtName, setWtName] = useState("");
  const [wtBusy, setWtBusy] = useState(false);
  const [wtError, setWtError] = useState("");

  const files = status?.files ?? [];
  const selectedFile = files.find(f => f.path === selectedPath) ?? files[0];

  useEffect(() => {
    if (!selectedFile) {
      setDiffData(null);
      setDiffError("");
      return;
    }
    let cancelled = false;
    setDiffLoading(true);
    setDiffError("");
    invoke<GitFileDiff>("git_file_diff", { workspace, path: selectedFile.path })
      .then(result => { if (!cancelled) setDiffData(result); })
      .catch(cause => { if (!cancelled) setDiffError(typeof cause === "string" ? cause : "读取 Diff 失败"); })
      .finally(() => { if (!cancelled) setDiffLoading(false); });
    return () => { cancelled = true; };
  }, [workspace, selectedFile?.path, status]);

  const loadWorktrees = useCallback(async () => {
    if (!workspace || !isTauri()) return;
    setWtLoading(true);
    setWtError("");
    try {
      const rows = await invoke<GitWorktree[]>("git_list_worktrees", { workspace });
      setWorktrees(rows ?? []);
    } catch (cause) {
      setWtError(typeof cause === "string" ? cause : "读取 Worktree 失败");
    } finally {
      setWtLoading(false);
    }
  }, [workspace]);

  useEffect(() => {
    if (tab === "worktrees") void loadWorktrees();
  }, [tab, loadWorktrees]);

  async function revertSelected() {
    if (!selectedFile || reverting) return;
    const prompt = selectedFile.status === "untracked"
      ? `确定删除未跟踪文件「${selectedFile.path}」？此操作不可撤销。`
      : `确定撤销「${selectedFile.path}」的全部未提交改动？此操作不可撤销。`;
    if (!window.confirm(prompt)) return;
    setReverting(true);
    setDiffError("");
    try {
      await invoke("git_revert_file", {
        workspace,
        path: selectedFile.path,
        untracked: selectedFile.status === "untracked",
      });
      await onRefresh();
    } catch (cause) {
      setDiffError(typeof cause === "string" ? cause : "撤销文件改动失败");
    } finally {
      setReverting(false);
    }
  }

  async function createWorktree(event: FormEvent) {
    event.preventDefault();
    const clean = wtName.trim();
    if (!clean || wtBusy) return;
    setWtBusy(true);
    setWtError("");
    try {
      const created = await invoke<GitWorktree>("git_create_worktree", { workspace, name: clean });
      setWtName("");
      await loadWorktrees();
      onUseWorkspace(created.path);
    } catch (cause) {
      setWtError(typeof cause === "string" ? cause : "创建 Worktree 失败");
    } finally {
      setWtBusy(false);
    }
  }

  async function removeWorktree(item: GitWorktree) {
    if (wtBusy || item.is_main) return;
    if (!window.confirm(`确定移除 Worktree「${item.branch}」？\n${item.path}`)) return;
    setWtBusy(true);
    setWtError("");
    try {
      await invoke("git_remove_worktree", { workspace, targetPath: item.path });
      await loadWorktrees();
    } catch (cause) {
      setWtError(typeof cause === "string" ? cause : "移除 Worktree 失败");
    } finally {
      setWtBusy(false);
    }
  }

  return (
    <aside className="diff-drawer" aria-label="变更审阅">
      <div className="diff-drawer-header">
        <div className="diff-drawer-title">
          <FileDiff size={15} />
          <strong>{status?.branch || "工作区变更"}</strong>
          {status?.is_worktree && <span className="diff-wt-tag">Worktree</span>}
        </div>
        <div className="diff-drawer-actions">
          <button type="button" className="icon-button" title="刷新变更" disabled={loading}
            onClick={() => { void onRefresh(); if (tab === "worktrees") void loadWorktrees(); }}>
            <RefreshCw size={13} className={loading ? "spinning" : ""} />
          </button>
          <button type="button" className="icon-button" title="关闭变更审阅" onClick={onClose}><X size={15} /></button>
        </div>
      </div>

      <div className="diff-drawer-tabs" role="tablist">
        <button type="button" role="tab" aria-selected={tab === "changes"} onClick={() => setTab("changes")}>
          变更 ({files.length})
          {status && (status.total_added > 0 || status.total_removed > 0) && (
            <span className="diff-stat">
              <em className="add">+{status.total_added}</em> <em className="del">-{status.total_removed}</em>
            </span>
          )}
        </button>
        <button type="button" role="tab" aria-selected={tab === "worktrees"} onClick={() => setTab("worktrees")}>
          <FolderGit2 size={13} /> Worktree
        </button>
      </div>

      {!status?.is_repo ? (
        <div className="diff-empty">当前目录不是 Git 仓库，无法显示文件改动与 Worktree。</div>
      ) : tab === "changes" ? (
        <div className="diff-changes-body">
          {!files.length ? (
            <div className="diff-empty">工作区干净，暂无未提交改动。</div>
          ) : (
            <>
              <div className="diff-file-list" role="listbox" aria-label="改动文件列表">
                {files.map(file => (
                  <button
                    type="button"
                    key={file.path}
                    role="option"
                    aria-selected={selectedFile?.path === file.path}
                    className={`diff-file-row ${selectedFile?.path === file.path ? "selected" : ""}`}
                    onClick={() => setSelectedPath(file.path)}
                    title={file.path}
                  >
                    <span className={`diff-mark ${file.status}`}>{statusMark[file.status] ?? "M"}</span>
                    <span className="diff-file-path">{file.path}</span>
                    <span className="diff-file-counts">
                      {file.added > 0 && <em className="add">+{file.added}</em>}
                      {file.removed > 0 && <em className="del">-{file.removed}</em>}
                    </span>
                  </button>
                ))}
              </div>

              {selectedFile && (
                <div className="diff-viewer">
                  <div className="diff-viewer-bar">
                    <span title={selectedFile.path}>{selectedFile.path}</span>
                    <button type="button" className="icon-button" title="复制相对路径" onClick={async () => {
                      try {
                        await navigator.clipboard.writeText(selectedFile.path);
                        setCopiedPath(selectedFile.path);
                        window.setTimeout(() => setCopiedPath(""), 1200);
                      } catch { /* clipboard unavailable */ }
                    }}>
                      {copiedPath === selectedFile.path ? <Check size={13} /> : <Copy size={13} />}
                    </button>
                    <button type="button" className="icon-button diff-revert-btn" title="撤销该文件改动" disabled={reverting} onClick={() => void revertSelected()}>
                      <RotateCcw size={13} />
                    </button>
                  </div>
                  {diffError && <div className="dialog-error" role="alert">{diffError}</div>}
                  {diffLoading ? (
                    <div className="diff-empty">正在读取 Diff…</div>
                  ) : diffData?.binary ? (
                    <div className="diff-empty">二进制文件，暂不预览文本 Diff。</div>
                  ) : diffData?.diff ? (
                    <pre className="diff-code">
                      {diffData.diff.split("\n").map((line, idx) => (
                        <span
                          key={idx}
                          className={
                            line.startsWith("@@") ? "hunk"
                              : line.startsWith("+") && !line.startsWith("+++") ? "insert"
                              : line.startsWith("-") && !line.startsWith("---") ? "delete"
                              : ""
                          }
                        >
                          {line + "\n"}
                        </span>
                      ))}
                    </pre>
                  ) : (
                    <div className="diff-empty">{diffData?.truncated ? "文件过大，已跳过文本预览。" : "无文本差异。"}</div>
                  )}
                  {diffData?.truncated && diffData.diff && <small className="diff-trunc-note">内容已截断至 256 KiB</small>}
                </div>
              )}
            </>
          )}
        </div>
      ) : (
        <div className="diff-wt-body">
          <form className="diff-wt-form" onSubmit={createWorktree}>
            <input
              aria-label="新建 Worktree 名称"
              placeholder="如 fix-auth（新建 wt/fix-auth）"
              value={wtName}
              maxLength={60}
              disabled={wtBusy}
              onChange={e => setWtName(e.target.value)}
            />
            <button type="submit" className="primary-button" disabled={wtBusy || !wtName.trim()}>
              <Plus size={14} /> 创建并切换
            </button>
          </form>
          {wtError && <div className="dialog-error" role="alert">{wtError}</div>}
          {wtLoading ? (
            <div className="diff-empty">正在读取 Worktree 列表…</div>
          ) : (
            <div className="diff-wt-list">
              {worktrees.map(item => (
                <div key={item.path} className={`diff-wt-row ${item.is_current ? "current" : ""}`}>
                  <button type="button" className="diff-wt-select" onClick={() => onUseWorkspace(item.path)} title={`将新任务目录设为 ${item.path}`}>
                    <GitBranch size={13} />
                    <div>
                      <strong>{item.branch}{item.is_main ? "（主仓库）" : ""}{item.is_current ? " · 当前" : ""}</strong>
                      <small>{item.path}</small>
                    </div>
                  </button>
                  {item.dirty && <span className="diff-dirty-badge">有改动</span>}
                  {!item.is_main && (
                    <button type="button" className="icon-button" title="移除 Worktree" disabled={wtBusy} onClick={() => void removeWorktree(item)}>
                      <Trash2 size={13} />
                    </button>
                  )}
                </div>
              ))}
            </div>
          )}
        </div>
      )}
    </aside>
  );
}
