import { useEffect, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { ChevronDown, ChevronRight, CornerDownRight, Eye, EyeOff, FolderOpen, GitBranch, Pin, PinOff, Plus, RefreshCw, RotateCcw, Search, X } from "lucide-react";
import type { LocalConversation, Session } from "./App";
import { clientName } from "./ClientPicker";
import { bookmark, historyScope, matchesTab, normalizeWorkspacePath, resolveTab, sameWorkspacePath, type SavedTab } from "./WorkspaceTabs";
import { sessionDotKind, type TerminalActivity } from "./SessionActivity";
import { formatForkRoute, formatRelativeTime, orderProjectThreads, reorderProjectPaths, resolveAssignedWorkspace, threadAssignmentKey, type ThreadNodeInput } from "./ThreadTree";

const pinnedKey = "workspace.pinned.v1";
const recentKey = "workspace.recent.v1";
const hiddenKey = "workspace.hidden.v1";
const orderKey = "workspace.projectOrder.v1";
const assignmentsKey = "workspace.threadProjects.v1";
const DEFAULT_VISIBLE_THREADS = 5;

function storedPaths(key: string): string[] {
  try {
    const value = JSON.parse(localStorage.getItem(key) ?? "[]");
    return Array.isArray(value) ? value.filter(path => typeof path === "string" && path.trim()) : [];
  } catch { return []; }
}

function storedMap(key: string): Record<string, string> {
  try {
    const value = JSON.parse(localStorage.getItem(key) ?? "{}");
    if (!value || typeof value !== "object" || Array.isArray(value)) return {};
    const out: Record<string, string> = {};
    for (const [k, v] of Object.entries(value)) {
      if (typeof k === "string" && typeof v === "string" && v.trim()) out[k] = v;
    }
    return out;
  } catch { return {}; }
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
  historyVersion?: number;
  onHistoryLoaded?: (rows: LocalConversation[]) => void;
  onForkHistory?: (entry: LocalConversation) => void;
  onOpenPalette?: () => void;
}

function attention(session: Session, state: TerminalActivity | undefined, unread: boolean) {
  if (session.exitCode !== null) return unread ? "新回复" : "";
  if (state?.phase === "awaiting_approval") return "待审批";
  if (state?.phase === "failed") return "失败";
  return unread ? "新回复" : "";
}

type ThreadPayload =
  | { kind: "live"; session: Session; entry?: LocalConversation }
  | { kind: "pending"; tab: SavedTab; entry?: LocalConversation }
  | { kind: "history"; entry: LocalConversation };

export function ProjectNavigator({ workspace, sessions, selected, pending, profiles, busy, activity, unread,
  choose, select, prepare, reopen, clear, historyVersion = 0, onHistoryLoaded, onForkHistory, onOpenPalette }: Props) {
  const input = useRef<HTMLInputElement>(null);
  const [query, setQuery] = useState("");
  const [onlyAttention, setOnlyAttention] = useState(false);
  const [pinned, setPinned] = useState(() => storedPaths(pinnedKey));
  const [recent, setRecent] = useState(() => storedPaths(recentKey));
  const [hidden, setHidden] = useState(() => storedPaths(hiddenKey));
  const [projectOrder, setProjectOrder] = useState(() => storedPaths(orderKey));
  const [assignments, setAssignments] = useState(() => storedMap(assignmentsKey));
  const [showHidden, setShowHidden] = useState(false);
  const [dragItem, setDragItem] = useState<
    | { kind: "project"; path: string }
    | { kind: "thread"; key: string; naturalWorkspace: string }
    | null
  >(null);
  const [dropTargetKey, setDropTargetKey] = useState("");
  const [history, setHistory] = useState<LocalConversation[]>([]);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState("");
  const [collapsed, setCollapsed] = useState<Set<string>>(() => new Set());
  const [expandedAll, setExpandedAll] = useState<Set<string>>(() => new Set());
  const onHistoryRef = useRef(onHistoryLoaded);
  onHistoryRef.current = onHistoryLoaded;
  const previousWorkspace = useRef(workspace);

  const selectedTab = sessions.find(s => s.id === selected);
  const current = selectedTab && !selectedTab.sshHost ? selectedTab.workspace : undefined;
  useEffect(() => {
    if (current) setRecent(paths => [current, ...paths.filter(p => !sameWorkspacePath(p, current))].slice(0, 16));
  }, [current]);
  useEffect(() => {
    if (workspace && !sameWorkspacePath(previousWorkspace.current, workspace)) {
      setHidden(items => items.some(p => sameWorkspacePath(p, workspace))
        ? items.filter(p => !sameWorkspacePath(p, workspace))
        : items);
    }
    previousWorkspace.current = workspace;
  }, [workspace]);
  useEffect(() => {
    try {
      localStorage.setItem(pinnedKey, JSON.stringify(pinned));
      localStorage.setItem(recentKey, JSON.stringify(recent));
      localStorage.setItem(hiddenKey, JSON.stringify(hidden));
      localStorage.setItem(orderKey, JSON.stringify(projectOrder));
      localStorage.setItem(assignmentsKey, JSON.stringify(assignments));
    } catch { setError("项目记录保存失败"); }
  }, [pinned, recent, hidden, projectOrder, assignments]);

  function hideProject(path: string) {
    setHidden(items => items.some(p => sameWorkspacePath(p, path)) ? items : [...items, path]);
    setPinned(items => items.filter(p => !sameWorkspacePath(p, path)));
  }

  function unhideProject(path: string) {
    setHidden(items => items.filter(p => !sameWorkspacePath(p, path)));
    const key = normalizeWorkspacePath(path);
    if (key) setCollapsed(prev => { const next = new Set(prev); next.delete(key); return next; });
  }

  function assignThread(key: string, naturalWorkspace: string, targetPath: string) {
    setAssignments(prev => {
      const next = { ...prev };
      if (sameWorkspacePath(naturalWorkspace, targetPath)) {
        delete next[key];
      } else {
        next[key] = targetPath;
      }
      return next;
    });
    unhideProject(targetPath);
  }

  function resetThreadAssignment(ref?: string, threadId?: string, tabId?: string) {
    setAssignments(prev => {
      const next = { ...prev };
      if (ref) delete next[`ref:${ref}`];
      if (threadId) delete next[`thread:${threadId}`];
      if (tabId) delete next[`tab:${tabId}`];
      return next;
    });
  }

  async function refresh() {
    if (loading) return;
    setLoading(true);
    try {
      const rows = await invoke<LocalConversation[]>("list_all_history");
      const active = (rows ?? []).filter(row => !row.archived && row.workspace && row.history_ref && row.id);
      setHistory(active);
      onHistoryRef.current?.(active);
      setError("");
    } catch { setError("项目历史读取失败，请刷新"); }
    finally { setLoading(false); }
  }

  useEffect(() => {
    let cancelled = false;
    invoke<LocalConversation[]>("list_all_history")
      .then(rows => {
        if (cancelled) return;
        const active = (rows ?? []).filter(row => !row.archived && row.workspace && row.history_ref && row.id);
        setHistory(active);
        onHistoryRef.current?.(active);
      })
      .catch(() => undefined);
    return () => { cancelled = true; };
  }, [historyVersion]);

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

  const hiddenKeys = new Set(hidden.map(normalizeWorkspacePath).filter(Boolean));
  const isHiddenPath = (path: string) => !onlyAttention && hiddenKeys.has(normalizeWorkspacePath(path));

  const sessionTargetPath = (s: Session) => {
    if (s.sshHost) return s.workspace;
    const entry = liveEntries.get(s.id);
    return resolveAssignedWorkspace(assignments, s.originalHistoryRef ?? entry?.history_ref, s.thread_id ?? entry?.id, s.id) ?? s.workspace;
  };
  const pendingTargetPath = (t: SavedTab) => {
    const entry = pendingEntries.get(t.slot);
    return resolveAssignedWorkspace(assignments, t.ref ?? entry?.history_ref, t.thread ?? entry?.id) ?? t.workspace;
  };
  const historyTargetPath = (row: LocalConversation) =>
    resolveAssignedWorkspace(assignments, row.history_ref, row.id) ?? row.workspace;

  const visible = sessions.filter(s => {
    const entry = liveEntries.get(s.id);
    const target = sessionTargetPath(s);
    if (!s.sshHost && isHiddenPath(target)) return false;
    return (!onlyAttention || notices.get(s.id)) &&
      matches(target, s.workspace, s.sshHost, s.customTitle, s.autoTitle, s.model, s.profileName, clientName[s.client], entry?.title, entry?.project_path, entry?.profile_name, s.forkSourceTitle, entry?.fork_source_title);
  });
  const waiting = onlyAttention ? [] : pending.filter(s => {
    const entry = pendingEntries.get(s.slot);
    const target = pendingTargetPath(s);
    if (isHiddenPath(target)) return false;
    return matches(target, s.workspace, s.customTitle, clientName[s.client], scopeProfileName(s), entry?.title, entry?.project_path, entry?.profile_name, entry?.fork_source_title);
  });
  const open = [...pending, ...sessions.filter(s => !s.sshHost && s.exitCode === null).map(bookmark)];
  const byKey = new Map<string, LocalConversation[]>();
  const displayPaths = new Map<string, string>();
  const register = (path: string) => {
    const key = normalizeWorkspacePath(path);
    if (key && !displayPaths.has(key)) displayPaths.set(key, path);
    return key;
  };

  if (!onlyAttention) {
    for (const row of history) {
      const target = historyTargetPath(row);
      if (isHiddenPath(target)) continue;
      if (!matches(target, row.workspace, row.title, row.model, row.project_path, row.profile_name, labels.get(row.profile_id), clientName[row.client], row.fork_source_title)) continue;
      if (open.some(tab => matchesTab(tab, row))) continue;
      const key = register(target);
      if (!key) continue;
      if (!byKey.has(key)) byKey.set(key, []);
      byKey.get(key)!.push(row);
    }
  }
  const pathKeys = new Set<string>();
  const addPath = (path: string) => {
    if (!path || isHiddenPath(path)) return;
    const key = register(path);
    if (key) pathKeys.add(key);
  };
  if (!onlyAttention) {
    for (const path of [workspace, ...projectOrder, ...recent]) if (path && matches(path)) addPath(path);
  }
  for (const s of visible) if (!s.sshHost) addPath(sessionTargetPath(s));
  for (const t of waiting) addPath(pendingTargetPath(t));
  for (const key of byKey.keys()) pathKeys.add(key);

  const pinnedKeys = new Set(pinned.map(normalizeWorkspacePath).filter(Boolean));
  const orderedKeys: string[] = [];
  const seenKeys = new Set<string>();
  for (const path of pinned) {
    if (isHiddenPath(path)) continue;
    const key = normalizeWorkspacePath(path);
    if (!key || seenKeys.has(key)) continue;
    if (pathKeys.has(key) || (!onlyAttention && matches(path))) {
      register(path);
      seenKeys.add(key);
      orderedKeys.push(key);
    }
  }
  for (const path of projectOrder) {
    const key = normalizeWorkspacePath(path);
    if (!key || seenKeys.has(key) || !pathKeys.has(key)) continue;
    seenKeys.add(key);
    orderedKeys.push(key);
  }
  for (const key of pathKeys) {
    if (seenKeys.has(key)) continue;
    seenKeys.add(key);
    orderedKeys.push(key);
  }
  const groups = orderedKeys.map(key => ({ key, path: displayPaths.get(key)! }));
  const visiblePaths = groups.map(g => g.path);

  function handleDropOnProject(targetPath: string, dataText?: string) {
    setDropTargetKey("");
    let active = dragItem;
    setDragItem(null);
    if (!active && dataText) {
      if (dataText.startsWith("project:")) {
        active = { kind: "project", path: dataText.slice("project:".length) };
      } else if (dataText.startsWith("thread:")) {
        const body = dataText.slice("thread:".length);
        const sep = body.indexOf("\u001f");
        if (sep > 0) active = { kind: "thread", key: body.slice(0, sep), naturalWorkspace: body.slice(sep + 1) };
      }
    }
    if (!active) return;
    if (active.kind === "project") {
      if (sameWorkspacePath(active.path, targetPath)) return;
      const srcPinned = pinnedKeys.has(normalizeWorkspacePath(active.path));
      const dstPinned = pinnedKeys.has(normalizeWorkspacePath(targetPath));
      if (srcPinned && dstPinned) {
        setPinned(prev => reorderProjectPaths(prev, prev, active!.path, targetPath, normalizeWorkspacePath));
      } else if (srcPinned && !dstPinned) {
        setPinned(prev => prev.filter(p => !sameWorkspacePath(p, active!.path)));
      } else if (!srcPinned && dstPinned) {
        setPinned(prev => {
          const next = prev.filter(p => !sameWorkspacePath(p, active!.path));
          const idx = next.findIndex(p => sameWorkspacePath(p, targetPath));
          if (idx >= 0) next.splice(idx, 0, active!.path);
          else next.push(active!.path);
          return next;
        });
      }
      setProjectOrder(prev => reorderProjectPaths(visiblePaths, prev, active!.path, targetPath, normalizeWorkspacePath));
      return;
    }
    assignThread(active.key, active.naturalWorkspace, targetPath);
  }
  const baseCounts = new Map<string, number>();
  for (const { path } of groups) {
    const name = pathBasename(path).toLocaleLowerCase();
    baseCounts.set(name, (baseCounts.get(name) ?? 0) + 1);
  }
  const ssh = visible.filter(s => s.sshHost);

  return <nav className="workspace-nav" aria-label="项目导航">
    <div className="sidebar-heading"><h2>项目与对话</h2>
      <button type="button" className="attention-filter" aria-pressed={onlyAttention} onClick={() => setOnlyAttention(!onlyAttention)}>需处理 {count}</button>
      <button className="icon-button" title="刷新项目历史" disabled={loading} onClick={() => void refresh()}><RefreshCw size={13} className={loading ? "spinning" : ""} /></button>
      <button className="icon-button" title="选择项目" onClick={choose}><FolderOpen size={15}/></button>
    </div>
    <div className="search-box project-search"><Search size={13}/>
      <input ref={input} aria-label="搜索项目和会话" placeholder="筛选项目或对话" value={query} onFocus={() => void refresh()}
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
        const live = visible.filter(t => !t.sshHost && sameWorkspacePath(sessionTargetPath(t), path));
        const pendingRows = waiting.filter(t => sameWorkspacePath(pendingTargetPath(t), path));
        const historyRows = byKey.get(key) ?? [];
        const rawNodes: ThreadNodeInput<ThreadPayload>[] = [
          ...live.map(session => {
            const entry = liveEntries.get(session.id);
            return {
              id: `live:${session.id}`,
              data: { kind: "live" as const, session, entry },
              ref: session.originalHistoryRef ?? entry?.history_ref,
              threadId: session.thread_id ?? entry?.id,
              forkSourceRef: session.forkSourceRef ?? entry?.fork_source_ref,
              forkSourceId: session.forkSourceId ?? entry?.fork_source_id,
              forkSourceTitle: session.forkSourceTitle ?? entry?.fork_source_title,
              forkSourceProfile: session.forkSourceProfile ?? entry?.fork_source_profile,
              updatedAt: entry?.updated_at ?? 0,
            };
          }),
          ...pendingRows.map(tab => {
            const entry = pendingEntries.get(tab.slot);
            return {
              id: `pending:${tab.slot}`,
              data: { kind: "pending" as const, tab, entry },
              ref: tab.ref ?? entry?.history_ref,
              threadId: tab.thread ?? entry?.id,
              forkSourceRef: entry?.fork_source_ref,
              forkSourceId: entry?.fork_source_id,
              forkSourceTitle: entry?.fork_source_title,
              forkSourceProfile: entry?.fork_source_profile,
              updatedAt: entry?.updated_at ?? 0,
            };
          }),
          ...historyRows.map(entry => ({
            id: `hist:${entry.history_ref}`,
            data: { kind: "history" as const, entry },
            ref: entry.history_ref,
            threadId: entry.id,
            forkSourceRef: entry.fork_source_ref,
            forkSourceId: entry.fork_source_id,
            forkSourceTitle: entry.fork_source_title,
            forkSourceProfile: entry.fork_source_profile,
            updatedAt: entry.updated_at,
          })),
        ];
        const tree = orderProjectThreads(rawNodes);
        const pin = pinnedKeys.has(key);
        const isCurrent = sameWorkspacePath(workspace, path);
        const isCollapsed = collapsed.has(key) && !needle && !onlyAttention;
        const showAll = !!needle || onlyAttention || expandedAll.has(key);
        const visibleTree = showAll ? tree : tree.slice(0, DEFAULT_VISIBLE_THREADS);
        const basename = pathBasename(path);
        const parent = (baseCounts.get(basename.toLocaleLowerCase()) ?? 0) > 1 ? pathParentName(path) : "";
        const dropClass = dropTargetKey === key
          ? (dragItem?.kind === "thread" ? " drop-assign" : " drop-reorder")
          : "";

        return <div key={key} className="project-group"
          onDragOver={event => {
            event.preventDefault();
            if (dropTargetKey !== key) setDropTargetKey(key);
          }}
          onDragLeave={event => {
            if (!event.currentTarget.contains(event.relatedTarget as Node | null) && dropTargetKey === key) {
              setDropTargetKey("");
            }
          }}
          onDrop={event => {
            event.preventDefault();
            handleDropOnProject(path, event.dataTransfer?.getData("text/plain"));
          }}>
          <div className={`project-actions${dropClass}`}
            draggable
            onDragStart={event => {
              setDragItem({ kind: "project", path });
              event.dataTransfer?.setData("text/plain", `project:${path}`);
              if (event.dataTransfer) event.dataTransfer.effectAllowed = "move";
            }}
            onDragEnd={() => { setDragItem(null); setDropTargetKey(""); }}>
            <button className="workspace-choice" title={path} aria-pressed={isCurrent} onClick={() => {
              if (isCurrent && !needle && !onlyAttention) {
                setCollapsed(prev => {
                  const next = new Set(prev);
                  if (next.has(key)) next.delete(key); else next.add(key);
                  return next;
                });
              } else {
                const target = live.find(t => t.id === selected && t.exitCode === null) ?? live.find(t => t.exitCode === null);
                if (target) select(target.id); else prepare(path);
                setCollapsed(prev => { const next = new Set(prev); next.delete(key); return next; });
              }
            }}>
              {isCollapsed ? <ChevronRight size={12} className="project-chevron" /> : <ChevronDown size={12} className="project-chevron" />}
              <FolderOpen size={13}/>
              <span>{parent ? `${basename} · ${parent}` : basename}</span>
              {isCollapsed && tree.length > 0 && <small>{tree.length}</small>}
            </button>
            <button className="icon-button project-pin" title={`${pin ? "取消置顶" : "置顶"} ${path}`} aria-pressed={pin}
              onClick={() => setPinned(pin ? pinned.filter(p => !sameWorkspacePath(p, path)) : [path, ...pinned])}>{pin ? <PinOff size={12}/> : <Pin size={12}/>}</button>
            <button className="icon-button project-hide" title={`从侧栏隐藏项目 ${path}`}
              onClick={() => hideProject(path)}><EyeOff size={12}/></button>
            <button className="icon-button" title={`在 ${path} 新建任务`} onClick={() => {
              prepare(path);
              setCollapsed(prev => { const next = new Set(prev); next.delete(key); return next; });
              requestAnimationFrame(() => document.getElementById("workspace")?.focus());
            }}><Plus size={13}/></button>
          </div>
          {!isCollapsed && visibleTree.map(node => {
            const padLeft = 18 + node.depth * 14;
            if (node.data.kind === "live") {
              const { session: t, entry } = node.data;
              const dot = sessionDotKind(t.exitCode, activity.get(t.id), unread.has(t.id));
              const label = t.customTitle ?? entry?.title ?? t.autoTitle ?? `${clientName[t.client]} · ${t.model}`;
              const route = node.isFork ? formatForkRoute(node.forkSourceProfile, t.profileName) : "";
              const badge = notices.get(t.id) || (t.exitCode !== null ? "已结束" : "");
              const reassigned = !sameWorkspacePath(path, t.workspace);
              const assignKey = threadAssignmentKey(t.originalHistoryRef ?? entry?.history_ref, t.thread_id ?? entry?.id, t.id);
              const tip = [label, `${clientName[t.client]} · ${t.profileName} · ${t.model}`,
                node.forkSourceTitle ? `分支自「${node.forkSourceTitle}」${route ? `（${route}）` : ""}` : "",
                reassigned ? `原始目录：${t.workspace}` : t.workspace].filter(Boolean).join("\n");
              return <div key={node.id} className={`thread-row ${node.nestedUnderParent ? "nested" : ""}`}
                style={{ paddingLeft: padLeft, ["--guide-x" as string]: `${padLeft - 7}px` }}
                draggable={!!assignKey}
                onDragStart={event => {
                  if (!assignKey) return;
                  event.stopPropagation();
                  setDragItem({ kind: "thread", key: assignKey, naturalWorkspace: t.workspace });
                  event.dataTransfer?.setData("text/plain", `thread:${assignKey}\u001f${t.workspace}`);
                  if (event.dataTransfer) event.dataTransfer.effectAllowed = "move";
                }}
                onDragEnd={() => { setDragItem(null); setDropTargetKey(""); }}>
                <button className="workspace-child thread-button" title={tip} aria-current={selected === t.id} onClick={() => select(t.id)}>
                  {node.nestedUnderParent ? <CornerDownRight size={11} className="thread-branch-icon" />
                    : <i className={`session-dot ${dot}`} aria-hidden="true" />}
                  <span className="thread-copy">
                    <span className="thread-title">{label}</span>
                    {route && <small className="thread-fork-route">{route}</small>}
                  </span>
                  {badge ? <small className={`child-badge ${dot}`}>{badge}</small>
                    : node.updatedAt > 0 ? <small className="thread-time">{formatRelativeTime(node.updatedAt)}</small> : null}
                </button>
                {reassigned && (
                  <button type="button" className="icon-button thread-reset-action" title="恢复默认目录归属"
                    onClick={() => resetThreadAssignment(t.originalHistoryRef ?? entry?.history_ref, t.thread_id ?? entry?.id, t.id)}>
                    <RotateCcw size={11} />
                  </button>
                )}
              </div>;
            }
            if (node.data.kind === "pending") {
              const { tab: t, entry } = node.data;
              const label = t.customTitle ?? entry?.title ?? clientName[t.client];
              const profile = scopeProfileName(t) ?? "";
              const route = node.isFork ? formatForkRoute(node.forkSourceProfile, profile) : "";
              const reassigned = !sameWorkspacePath(path, t.workspace);
              const assignKey = threadAssignmentKey(t.ref ?? entry?.history_ref, t.thread ?? entry?.id);
              const tip = [label, `${clientName[t.client]}${profile ? ` · ${profile}` : ""}`,
                node.forkSourceTitle ? `分支自「${node.forkSourceTitle}」` : "",
                reassigned ? `原始目录：${t.workspace}` : t.workspace].filter(Boolean).join("\n");
              const accessibleName = `${t.ref || t.thread ? "恢复上次标签" : "查看项目历史"} · ${label}`;
              return <div key={node.id} className={`thread-row ${node.nestedUnderParent ? "nested" : ""}`}
                style={{ paddingLeft: padLeft, ["--guide-x" as string]: `${padLeft - 7}px` }}
                draggable={!!assignKey}
                onDragStart={event => {
                  if (!assignKey) return;
                  event.stopPropagation();
                  setDragItem({ kind: "thread", key: assignKey, naturalWorkspace: t.workspace });
                  event.dataTransfer?.setData("text/plain", `thread:${assignKey}\u001f${t.workspace}`);
                  if (event.dataTransfer) event.dataTransfer.effectAllowed = "move";
                }}
                onDragEnd={() => { setDragItem(null); setDropTargetKey(""); }}>
                <button className="workspace-child thread-button" disabled={busy} title={tip} aria-label={accessibleName}
                  aria-current={!selected && !!t.selected} onClick={() => reopen(t)}>
                  {node.nestedUnderParent ? <CornerDownRight size={11} className="thread-branch-icon" />
                    : node.isFork ? <GitBranch size={11} className="thread-branch-icon" />
                    : <span className="thread-idle-dot" aria-hidden="true" />}
                  <span className="thread-copy">
                    <span className="thread-title">{label}</span>
                    {route && <small className="thread-fork-route">{route}</small>}
                  </span>
                  {t.selected ? <small className="thread-time">上次</small>
                    : node.updatedAt > 0 ? <small className="thread-time">{formatRelativeTime(node.updatedAt)}</small> : null}
                </button>
                {reassigned && (
                  <button type="button" className="icon-button thread-reset-action" title="恢复默认目录归属"
                    onClick={() => resetThreadAssignment(t.ref ?? entry?.history_ref, t.thread ?? entry?.id)}>
                    <RotateCcw size={11} />
                  </button>
                )}
              </div>;
            }
            const { entry: row } = node.data;
            const profile = row.scope === "global" ? "系统全局" : row.profile_name;
            const route = node.isFork ? formatForkRoute(node.forkSourceProfile, profile) : "";
            const sub = route || row.project_path || "";
            const reassigned = !sameWorkspacePath(path, row.workspace);
            const assignKey = threadAssignmentKey(row.history_ref, row.id);
            const tip = [row.title, `${clientName[row.client]} · ${profile} · ${row.model}`,
              node.forkSourceTitle ? `分支自「${node.forkSourceTitle}」${route ? `（${route}）` : ""}` : "",
              reassigned ? `原始目录：${row.workspace}` : row.workspace].filter(Boolean).join("\n");
            return <div key={node.id} className={`thread-row history-item ${node.nestedUnderParent ? "nested" : ""}`}
              style={{ paddingLeft: padLeft, ["--guide-x" as string]: `${padLeft - 7}px` }}
              draggable={!!assignKey}
              onDragStart={event => {
                if (!assignKey) return;
                event.stopPropagation();
                setDragItem({ kind: "thread", key: assignKey, naturalWorkspace: row.workspace });
                event.dataTransfer?.setData("text/plain", `thread:${assignKey}\u001f${row.workspace}`);
                if (event.dataTransfer) event.dataTransfer.effectAllowed = "move";
              }}
              onDragEnd={() => { setDragItem(null); setDropTargetKey(""); }}>
              <button className="workspace-child thread-button" disabled={busy} title={tip}
                onClick={() => reopen({slot: -1, workspace: row.workspace, client: row.client, scope: historyScope(row), ref: row.history_ref, thread: row.id, profileId: row.profile_id})}>
                {node.nestedUnderParent ? <CornerDownRight size={11} className="thread-branch-icon" />
                  : node.isFork ? <GitBranch size={11} className="thread-branch-icon" />
                  : <span className="thread-idle-dot" aria-hidden="true" />}
                <span className="thread-copy">
                  <span className="thread-title">{row.title}</span>
                  {sub && <small className={route ? "thread-fork-route" : "thread-sub"}>{sub}</small>}
                </span>
                {row.updated_at > 0 && <small className="thread-time">{formatRelativeTime(row.updated_at)}</small>}
              </button>
              {reassigned && (
                <button type="button" className="icon-button thread-reset-action" title="恢复默认目录归属"
                  onClick={() => resetThreadAssignment(row.history_ref, row.id)}>
                  <RotateCcw size={11} />
                </button>
              )}
              {onForkHistory && (
                <button type="button" className="icon-button thread-fork-action" disabled={busy}
                  title={`从「${row.title}」换 API 继续（分支）`}
                  onClick={() => onForkHistory(row)}>
                  <GitBranch size={12} />
                </button>
              )}
            </div>;
          })}
          {!isCollapsed && !showAll && tree.length > DEFAULT_VISIBLE_THREADS && (
            <button type="button" className="thread-more" onClick={() => setExpandedAll(prev => new Set(prev).add(key))}>
              显示其余 {tree.length - DEFAULT_VISIBLE_THREADS} 条对话
            </button>
          )}
          {!isCollapsed && expandedAll.has(key) && !needle && !onlyAttention && tree.length > DEFAULT_VISIBLE_THREADS && (
            <button type="button" className="thread-more" onClick={() => setExpandedAll(prev => { const next = new Set(prev); next.delete(key); return next; })}>
              收起较早对话
            </button>
          )}
        </div>;
      })}
      {ssh.map(t => <button key={t.id} className="workspace-choice" title={t.workspace} aria-current={selected === t.id} onClick={() => select(t.id)}>
        <FolderOpen size={13}/><span>SSH · {t.sshHost} · {pathBasename(t.workspace)}</span></button>)}
      {!!pending.length && !onlyAttention && <button className="workspace-child" onClick={clear}>清除上次标签记录</button>}
      {!!hidden.length && !onlyAttention && (
        <div className="hidden-projects-section">
          <div className="hidden-projects-header">
            <button type="button" className="hidden-projects-toggle" onClick={() => setShowHidden(v => !v)}>
              {showHidden ? <ChevronDown size={11} /> : <ChevronRight size={11} />}
              <EyeOff size={11} />
              <span>已隐藏 {hidden.length} 个项目</span>
            </button>
            {showHidden && (
              <button type="button" className="hidden-projects-all" onClick={() => { setHidden([]); setShowHidden(false); }}>
                全部显示
              </button>
            )}
          </div>
          {showHidden && hidden.map(path => (
            <div key={path} className="hidden-project-row">
              <span title={path}>{pathBasename(path)}</span>
              <button type="button" className="hidden-project-restore" title={`恢复显示 ${path}`} onClick={() => unhideProject(path)}>
                <Eye size={11} />显示
              </button>
            </div>
          ))}
        </div>
      )}
    </div>
  </nav>;
}
