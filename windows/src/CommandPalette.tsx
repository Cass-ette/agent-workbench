import { useEffect, useMemo, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { Command, FileDiff, FolderOpen, GitBranch, History, KeyRound, MessageSquare, Search, Settings2, TerminalSquare, X } from "lucide-react";
import type { LocalConversation, Session } from "./App";
import { clientName } from "./ClientPicker";
import { historyScope, type SavedTab } from "./WorkspaceTabs";
import { pathBasename } from "./ProjectNavigator";

export interface PaletteProfile {
  id: string;
  name: string;
  gateway: string;
}

interface PaletteItem {
  id: string;
  group: string;
  title: string;
  subtitle?: string;
  shortcut?: string;
  icon: "action" | "diff" | "fork" | "mode" | "profile" | "session" | "history";
  keywords: string;
  run: () => void;
}

export function CommandPalette({
  sessions,
  selectedSessionId,
  pendingTabs,
  profiles,
  selectedProfileId,
  activeSession,
  diffOpen,
  onClose,
  onSelectSession,
  onReopenTab,
  onSelectProfile,
  onToggleDiff,
  onToggleConversation,
  onOpenFork,
  onToggleSetup,
  onOpenHistory,
  onOpenSSH,
  onOpenPhone,
  onOpenTools,
}: {
  sessions: Session[];
  selectedSessionId: string;
  pendingTabs: SavedTab[];
  profiles: PaletteProfile[];
  selectedProfileId: string;
  activeSession?: Session;
  diffOpen: boolean;
  onClose: () => void;
  onSelectSession: (id: string) => void;
  onReopenTab: (tab: SavedTab) => void;
  onSelectProfile: (profile: PaletteProfile) => void;
  onToggleDiff: () => void;
  onToggleConversation?: () => void;
  onOpenFork?: () => void;
  onToggleSetup?: () => void;
  onOpenHistory: () => void;
  onOpenSSH: () => void;
  onOpenPhone: () => void;
  onOpenTools: () => void;
}) {
  const inputRef = useRef<HTMLInputElement>(null);
  const [query, setQuery] = useState("");
  const [cursor, setCursor] = useState(0);
  const [history, setHistory] = useState<LocalConversation[]>([]);

  useEffect(() => {
    inputRef.current?.focus();
    let cancelled = false;
    invoke<LocalConversation[]>("list_all_history")
      .then(rows => { if (!cancelled) setHistory((rows ?? []).filter(r => !r.archived && r.workspace && r.history_ref && r.id).slice(0, 60)); })
      .catch(() => undefined);
    return () => { cancelled = true; };
  }, []);

  const items = useMemo<PaletteItem[]>(() => {
    const list: PaletteItem[] = [];
    if (onOpenFork) {
      list.push({
        id: "act:fork",
        group: "核心动作",
        title: "换 API 继续（注入当前上下文）",
        subtitle: "保留原对话，分支到另一套调用配置或模型",
        icon: "fork",
        keywords: "api fork branch switch 换api 分支 注入 上下文",
        run: () => { onClose(); onOpenFork(); },
      });
    }
    if (onToggleConversation) {
      list.push({
        id: "act:mode",
        group: "核心动作",
        title: activeSession?.conversation ? "切回终端视图" : "切换到图形对话视图",
        subtitle: "同一会话无缝切换终端与图形界面",
        shortcut: "Ctrl+Shift+M",
        icon: "mode",
        keywords: "terminal chat view 终端 图形 对话 切换",
        run: () => { onClose(); onToggleConversation(); },
      });
    }
    list.push({
      id: "act:diff",
      group: "核心动作",
      title: diffOpen ? "关闭变更审阅与 Worktree 面板" : "打开变更审阅与 Worktree 面板",
      subtitle: "查看当前项目 Git Diff、撤销单文件或创建并行 Worktree",
      icon: "diff",
      keywords: "git diff changes worktree 变更 审阅 差异 分支 隔离",
      run: () => { onClose(); onToggleDiff(); },
    });
    if (onToggleSetup) {
      list.push({
        id: "act:setup",
        group: "核心动作",
        title: "展开 / 收起新任务配置栏",
        icon: "action",
        keywords: "setup launch config 新任务 配置 展开 收起",
        run: () => { onClose(); onToggleSetup(); },
      });
    }
    list.push(
      {
        id: "act:history",
        group: "核心动作",
        title: "浏览全部本地对话历史",
        icon: "history",
        keywords: "history resume 历史 恢复 归档 分类",
        run: () => { onClose(); onOpenHistory(); },
      },
      {
        id: "act:ssh",
        group: "核心动作",
        title: "在 SSH 服务器直接运行",
        icon: "action",
        keywords: "ssh remote server 服务器 远端",
        run: () => { onClose(); onOpenSSH(); },
      },
      {
        id: "act:phone",
        group: "核心动作",
        title: "手机连接与接续",
        icon: "action",
        keywords: "phone mobile qr relay 手机 扫码 接续",
        run: () => { onClose(); onOpenPhone(); },
      },
      {
        id: "act:tools",
        group: "核心动作",
        title: "工具与插件（MCP / 技能）",
        icon: "action",
        keywords: "tools mcp plugins skills 工具 插件 技能",
        run: () => { onClose(); onOpenTools(); },
      },
    );

    for (const profile of profiles) {
      list.push({
        id: `profile:${profile.id}`,
        group: "快速切换调用配置",
        title: profile.name + (profile.id === selectedProfileId ? " · 当前" : ""),
        subtitle: profile.gateway,
        icon: "profile",
        keywords: `api profile key ${profile.name} ${profile.gateway}`,
        run: () => { onClose(); onSelectProfile(profile); },
      });
    }

    for (const s of sessions) {
      const label = s.customTitle ?? s.autoTitle ?? `${clientName[s.client]} · ${pathBasename(s.workspace)}`;
      list.push({
        id: `session:${s.id}`,
        group: "已打开会话",
        title: label,
        subtitle: `${s.profileName} · ${s.model} · ${s.workspace}` + (s.id === selectedSessionId ? " · 当前" : ""),
        icon: "session",
        keywords: `${label} ${s.workspace} ${clientName[s.client]} ${s.model} ${s.profileName} ${s.sshHost ?? ""}`,
        run: () => { onClose(); onSelectSession(s.id); },
      });
    }

    for (const tab of pendingTabs) {
      list.push({
        id: `pending:${tab.slot}`,
        group: "待恢复标签",
        title: `${tab.customTitle ?? clientName[tab.client]} · ${pathBasename(tab.workspace)}`,
        subtitle: tab.workspace,
        icon: "history",
        keywords: `${tab.customTitle ?? ""} ${tab.workspace} ${clientName[tab.client]} 恢复`,
        run: () => { onClose(); onReopenTab(tab); },
      });
    }

    for (const row of history) {
      list.push({
        id: `history:${row.history_ref}`,
        group: "历史对话",
        title: row.title,
        subtitle: `${clientName[row.client]} · ${row.profile_name || "系统 CLI"} · ${row.project_path ? row.project_path + " · " : ""}${row.workspace}`,
        icon: "history",
        keywords: `${row.title} ${row.workspace} ${row.model} ${row.profile_name} ${row.project_path ?? ""} ${clientName[row.client]}`,
        run: () => {
          onClose();
          onReopenTab({
            slot: -1,
            workspace: row.workspace,
            client: row.client,
            scope: historyScope(row),
            ref: row.history_ref,
            thread: row.id,
            profileId: row.profile_id,
          });
        },
      });
    }
    return list;
  }, [sessions, selectedSessionId, pendingTabs, profiles, selectedProfileId, activeSession, diffOpen, history,
    onClose, onSelectSession, onReopenTab, onSelectProfile, onToggleDiff, onToggleConversation, onOpenFork,
    onToggleSetup, onOpenHistory, onOpenSSH, onOpenPhone, onOpenTools]);

  const filtered = useMemo(() => {
    const terms = query.trim().toLocaleLowerCase().split(/\s+/).filter(Boolean);
    if (!terms.length) return items.slice(0, 24);
    return items.filter(item => {
      const hay = `${item.title} ${item.subtitle ?? ""} ${item.keywords}`.toLocaleLowerCase();
      return terms.every(term => hay.includes(term));
    }).slice(0, 32);
  }, [items, query]);

  useEffect(() => { setCursor(0); }, [query]);

  function renderIcon(kind: PaletteItem["icon"]) {
    switch (kind) {
      case "fork": return <GitBranch size={14} />;
      case "diff": return <FileDiff size={14} />;
      case "mode": return activeSession?.conversation ? <TerminalSquare size={14} /> : <MessageSquare size={14} />;
      case "profile": return <KeyRound size={14} />;
      case "session": return <FolderOpen size={14} />;
      case "history": return <History size={14} />;
      default: return <Settings2 size={14} />;
    }
  }

  return (
    <div
      className="dialog-backdrop palette-backdrop"
      role="presentation"
      onMouseDown={e => { if (e.target === e.currentTarget) onClose(); }}
    >
      <section
        className="command-palette"
        role="dialog"
        aria-modal="true"
        aria-label="命令面板"
        onKeyDown={e => {
          if (e.key === "Escape") { e.preventDefault(); onClose(); }
          else if (e.key === "ArrowDown") { e.preventDefault(); setCursor(i => Math.min(i + 1, Math.max(0, filtered.length - 1))); }
          else if (e.key === "ArrowUp") { e.preventDefault(); setCursor(i => Math.max(i - 1, 0)); }
          else if (e.key === "Enter" && !e.nativeEvent.isComposing) {
            e.preventDefault();
            filtered[cursor]?.run();
          }
        }}
      >
        <div className="palette-input-row">
          <Search size={15} />
          <input
            ref={inputRef}
            aria-label="搜索命令、项目、会话或配置"
            placeholder="搜索项目、会话、API 配置或动作…"
            value={query}
            onChange={e => setQuery(e.target.value)}
          />
          <kbd>Esc</kbd>
          <button type="button" className="icon-button" title="关闭命令面板" onClick={onClose}><X size={15} /></button>
        </div>
        <div className="palette-results" role="listbox" aria-label="命令结果">
          {!filtered.length ? (
            <div className="diff-empty"><Command size={14} /> 没有匹配的命令或会话</div>
          ) : (
            filtered.map((item, index) => (
              <button
                type="button"
                key={item.id}
                role="option"
                aria-selected={index === cursor}
                className={`palette-item ${index === cursor ? "active" : ""}`}
                onMouseEnter={() => setCursor(index)}
                onClick={item.run}
              >
                <span className="palette-icon">{renderIcon(item.icon)}</span>
                <span className="palette-copy">
                  <strong>{item.title}</strong>
                  {item.subtitle && <small>{item.subtitle}</small>}
                </span>
                <span className="palette-group">{item.shortcut ? <kbd>{item.shortcut}</kbd> : item.group}</span>
              </button>
            ))
          )}
        </div>
      </section>
    </div>
  );
}
