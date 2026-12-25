import { useEffect, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { FolderOpen, Pin, PinOff, Plus, RefreshCw, Search, X } from "lucide-react";
import type { LocalConversation, Session } from "./App";
import { clientName } from "./ClientPicker";
import { bookmark, historyScope, matchesTab, normalizeWorkspacePath, resolveTab, sameWorkspacePath, type SavedTab } from "./WorkspaceTabs";
import { sessionDotKind, type TerminalActivity } from "./SessionActivity";

const pinnedKey = "workspace.pinned.v1";
const recentKey = "workspace.recent.v1";
function storedPaths(key: string): string[] {
  try {
    const value = JSON.parse(localStorage.getItem(key) ?? "[]");
    return Array.isArray(value) ? value.filter(path => typeof path === "string" && path.trim()) : [];
  } catch { return []; }
}

export function pathBasename(path: string) {
  const parts = path.split(/[\\/]/).filter(Boolean);
  return parts[parts.length - 1] ?? path;
}

function pathParentName(path: string) {
  const parts = path.split(/[\\/]/).filter(Boolean);
  return parts.length > 1 ? parts[parts.length - 2] : "";
}

interface Props {
  workspace: string;
  sessions: Session[];
  selected: string;
  pending: SavedTab[];
  profiles: { id: string; name: string }[];
  busy: boolean;
  activity: Map<string, TerminalActivity>;
  unread: Set<string>;
  choose: () => void;
  select: (id: string) => void;
  prepare: (path: string) => void;
  reopen: (tab: SavedTab) => void;
  clear: () => void;
  onHistoryLoaded?: (rows: LocalConversation[]) => void;
  onOpenPalette?: () => void;
}

function attention(session: Session, state: TerminalActivity | undefined, unread: boolean) {
  if (session.exitCode !== null) return unread ? "新回复" : "";
  if (state?.phase === "awaiting_approval") return "待审批";
  if (state?.phase === "failed") return "失败";
  return unread ? "新回复" : "";
}

export function ProjectNavigator({ workspace, sessions, selected, pending, profiles, busy, activity, unread,
  choose, select, prepare, reopen, clear, onHistoryLoaded, onOpenPalette }: Props) {
  const input = useRef<HTMLInputElement>(null);
  const [query, setQuery] = useState("");
  const [onlyAttention, setOnlyAttention] = useState(false);
  const [pinned, setPinned] = useState(() => storedPaths(pinnedKey));
  const [recent, setRecent] = useState(() => storedPaths(recentKey));
  const [history, setHistory] = useState<LocalConversation[]>([]);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState("");
  const [expanded, setExpanded] = useState("");
  const selectedTab = sessions.find(s => s.id === selected);
  const current = selectedTab && !selectedTab.sshHost ? selectedTab.workspace : undefined;
  useEffect(() => {
    if (current) setRecent(paths => [current, ...paths.filter(p => !sameWorkspacePath(p, current))].slice(0, 16));
  }, [current]);
  useEffect(() => {
    try {
      localStorage.setItem(pinnedKey, JSON.stringify(pinned));
      localStorage.setItem(recentKey, JSON.stringify(recent));
    } catch { setError("项目记录保存失败"); }
  }, [pinned, recent]);

  async function refresh() {
    if (loading) return;
    setLoading(true);
    try {
      const rows = await invoke<LocalConversation[]>("list_all_history");
      const active = (rows ?? []).filter(row => !row.archived && row.workspace && row.history_ref && row.id);
      setHistory(active);
      onHistoryLoaded?.(active);
      setError("");
    } catch { setError("项目历史读取失败，请刷新"); }
    finally { setLoading(false); }
  }

  const needle = query.trim().toLocaleLowerCase();
  const matches = (...terms: (string | undefined)[]) => !needle || terms.some(t => t?.toLocaleLowerCase().includes(needle));
  const notices = new Map(sessions.map(tab => [tab.id, attention(tab, activity.get(tab.id), unread.has(tab.id))]));
  const count = [...notices.values()].filter(Boolean).length;
  const labels = new Map(profiles.map(p => [p.id, p.name]));
  const scopeProfileName = (tab: SavedTab) => tab.scope === "global" || tab.profileId === "global"
    ? "系统 CLI"
    : tab.scope === "official" || tab.profileId === "official-codex"
      ? "Codex 官方账号"
      : labels.get(tab.profileId ?? "");

  const liveEntries = new Map(sessions.filter(s => !s.sshHost).map(s => [s.id, resolveTab(bookmark(s), history)]));
  const pendingEntries = new Map(pending.map(t => [t.slot, resolveTab(t, history)]));

  const visible = sessions.filter(s => {
    const entry = liveEntries.get(s.id);
    return (!onlyAttention || notices.get(s.id)) &&
      matches(s.workspace, s.sshHost, s.customTitle, s.model, s.profileName, clientName[s.client], entry?.title, entry?.project_path, entry?.profile_name);
  });
  const waiting = onlyAttention ? [] : pending.filter(s => {
    const entry = pendingEntries.get(s.slot);
    return matches(s.workspace, s.customTitle, clientName[s.client], scopeProfileName(s), entry?.title, entry?.project_path, entry?.profile_name);
  });
  const open = [...pending, ...sessions.filter(s => !s.sshHost && s.exitCode === null).map(bookmark)];
  const byKey = new Map<string, LocalConversation[]>();
  const displayPaths = new Map<string, string>();
  const register = (path: string) => {
    const key = normalizeWorkspacePath(path);
    if (key && !displayPaths.has(key)) displayPaths.set(key, path);
    return key;
  };

  if (!onlyAttention && (needle || expanded)) {
    for (const row of history) {
      if (!needle && !sameWorkspacePath(row.workspace, expanded)) continue;
      if (!matches(row.workspace, row.title, row.model, row.project_path, row.profile_name, labels.get(row.profile_id), clientName[row.client])) continue;
      if (open.some(tab => matchesTab(tab, row))) continue;
      const key = register(row.workspace);
      if (!key) continue;
      if (!byKey.has(key)) byKey.set(key, []);
      byKey.get(key)!.push(row);
    }
  }
  const pathKeys = new Set<string>();
  const addPath = (path: string) => { const key = register(path); if (key) pathKeys.add(key); };
  if (!onlyAttention) {
    for (const path of [workspace, ...recent]) if (path && matches(path)) addPath(path);
  }
  for (const s of visible) if (!s.sshHost) addPath(s.workspace);
  for (const t of waiting) addPath(t.workspace);
  for (const key of byKey.keys()) pathKeys.add(key);

  const pinnedKeys = new Set(pinned.map(normalizeWorkspacePath).filter(Boolean));
  const orderedKeys: string[] = [];
  const seenKeys = new Set<string>();
  for (const path of pinned) {
    const key = normalizeWorkspacePath(path);
    if (!key || seenKeys.has(key)) continue;
    if (pathKeys.has(key) || (!onlyAttention && matches(path))) {
      register(path);
      seenKeys.add(key);
      orderedKeys.push(key);
    }
  }
  for (const key of pathKeys) {
    if (seenKeys.has(key)) continue;
    seenKeys.add(key);
    orderedKeys.push(key);
  }
  const groups = orderedKeys.map(key => ({ key, path: displayPaths.get(key)! }));
  const baseCounts = new Map<string, number>();
  for (const { path } of groups) {
    const name = pathBasename(path).toLocaleLowerCase();
    baseCounts.set(name, (baseCounts.get(name) ?? 0) + 1);
  }
  const ssh = visible.filter(s => s.sshHost);

  return <nav className="workspace-nav" aria-label="项目导航">
    <div className="sidebar-heading"><h2>项目</h2>
      <button type="button" className="attention-filter" aria-pressed={onlyAttention} onClick={() => setOnlyAttention(!onlyAttention)}>需处理 {count}</button>
      <button className="icon-button" title="刷新项目历史" disabled={loading} onClick={() => void refresh()}><RefreshCw size={13}/></button>
      <button className="icon-button" title="选择项目" onClick={choose}><FolderOpen size={16}/></button>
    </div>
    <div className="search-box project-search"><Search size={13}/>
      <input ref={input} aria-label="搜索项目和会话" placeholder="搜索项目和会话" value={query} onFocus={() => void refresh()}
        onChange={event => setQuery(event.target.value)} onKeyDown={event => {
          if (event.key === "Escape") { setQuery(""); event.currentTarget.blur(); }
        }}/>
      {query ? <button className="icon-button" title="清空项目搜索" onClick={() => setQuery("")}><X size={13}/></button>
        : <button type="button" className="palette-hint-btn" title="打开命令面板 (Ctrl+K)" onClick={onOpenPalette}><kbd>Ctrl+K</kbd></button>}
    </div>
    {error && <small role="status">{error}</small>}
    <div className="project-results">
      {!groups.length && !ssh.length && <small>{loading ? "正在查找…" : onlyAttention ? "暂无待处理会话" : "没有匹配的项目"}</small>}
      {groups.map(({ key, path }) => {
        const live = visible.filter(t => !t.sshHost && sameWorkspacePath(t.workspace, path));
        const pin = pinnedKeys.has(key);
        const basename = pathBasename(path);
        const parent = (baseCounts.get(basename.toLocaleLowerCase()) ?? 0) > 1 ? pathParentName(path) : "";
        return <div key={key}>
          <div className="project-actions">
            <button className="workspace-choice" title={path} aria-pressed={sameWorkspacePath(workspace, path)} onClick={() => {
              const target = live.find(t => t.id === selected && t.exitCode === null) ?? live.find(t => t.exitCode === null);
              if (target) select(target.id); else prepare(path);
              if (!needle && !onlyAttention) {
                if (!sameWorkspacePath(expanded, path)) void refresh();
                setExpanded(sameWorkspacePath(expanded, path) ? "" : path);
              }
            }}><FolderOpen size={14}/><span>{parent ? `${basename} · ${parent}` : basename}</span><small>{live.filter(t => t.exitCode === null).length}</small></button>
            <button className="icon-button project-pin" title={`${pin ? "取消置顶" : "置顶"} ${path}`} aria-pressed={pin}
              onClick={() => setPinned(pin ? pinned.filter(p => !sameWorkspacePath(p, path)) : [path, ...pinned])}>{pin ? <PinOff size={13}/> : <Pin size={13}/>}</button>
            <button className="icon-button" title={`在 ${path} 新建任务`} onClick={() => {
              prepare(path); requestAnimationFrame(() => document.getElementById("workspace")?.focus());
            }}><Plus size={14}/></button>
          </div>
          {live.map(t => {
            const dot = sessionDotKind(t.exitCode, activity.get(t.id), unread.has(t.id));
            return <button key={t.id} className="workspace-child" aria-current={selected === t.id} onClick={() => select(t.id)}>
              <i className={`session-dot ${dot}`} aria-hidden="true" />
              <span>{t.customTitle ?? liveEntries.get(t.id)?.title ?? t.autoTitle ?? `${clientName[t.client]} · ${t.model}`}</span>
              {(notices.get(t.id) || t.exitCode !== null) && <small className={`child-badge ${dot}`}>{notices.get(t.id) || "已结束"}</small>}</button>;
          })}
          {waiting.filter(t => sameWorkspacePath(t.workspace, path)).map(t => <button className="workspace-child" key={t.slot} disabled={busy}
            title={pendingEntries.get(t.slot)?.title}
            aria-current={!selected && !!t.selected} onClick={() => reopen(t)}>
            <span>{t.ref || t.thread ? "恢复上次标签" : "查看项目历史"} · {t.customTitle ?? pendingEntries.get(t.slot)?.title ?? clientName[t.client]}</span>
            {t.selected && <small>上次选中</small>}</button>)}
          {byKey.get(key)?.map(row => <button className="workspace-child" key={row.history_ref} disabled={busy} title={`${row.title} · ${row.profile_name}`}
            onClick={() => reopen({slot: -1, workspace: row.workspace, client: row.client, scope: historyScope(row), ref: row.history_ref, thread: row.id, profileId: row.profile_id})}>
            <span>历史 · {row.title}</span></button>)}
        </div>;
      })}
      {ssh.map(t => <button key={t.id} className="workspace-choice" title={t.workspace} aria-current={selected === t.id} onClick={() => select(t.id)}>
        <FolderOpen size={14}/><span>SSH · {t.sshHost} · {pathBasename(t.workspace)}</span></button>)}
      {!!pending.length && !onlyAttention && <button className="workspace-child" onClick={clear}>清除上次标签记录</button>}
    </div>
  </nav>;
}
