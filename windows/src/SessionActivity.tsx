import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { invoke, isTauri } from "@tauri-apps/api/core";
import { ArrowDown, Eye, TerminalSquare } from "lucide-react";

export interface TerminalActivity {
  id: string;
  running: boolean;
  last_activity?: number;
  remote_control?: boolean;
  phase?: "unknown" | "working" | "completed" | "interrupted" | "failed" | "awaiting_approval";
  reply_id?: string;
}

export function phaseLabel(phase: TerminalActivity["phase"]) {
  switch (phase) {
    case "working": return "处理中";
    case "awaiting_approval": return "待审批";
    case "completed": return "本轮结束";
    case "failed": return "本轮失败";
    case "interrupted": return "已中断";
    default: return "";
  }
}

interface Tab { id: string; client: string; exitCode: number | null }

export function useSessionActivity(sessions: Tab[], selected: string, listOpen: boolean) {
  const [activity, setActivity] = useState(new Map<string, TerminalActivity>());
  const [unavailable, setUnavailable] = useState(false);
  const seen = useRef(new Map<string, string>());
  const [unread, setUnread] = useState(new Set<string>());
  const [focused, setFocused] = useState(() => document.hasFocus());
  const monitor = sessions.some(s => s.client === "codex" && s.exitCode === null);

  useEffect(() => {
    const update = () => setFocused(document.hasFocus() && !document.hidden);
    window.addEventListener("focus", update);
    window.addEventListener("blur", update);
    document.addEventListener("visibilitychange", update);
    return () => {
      window.removeEventListener("focus", update);
      window.removeEventListener("blur", update);
      document.removeEventListener("visibilitychange", update);
    };
  }, []);

  useEffect(() => {
    if (!isTauri() || !(monitor || listOpen)) return;
    let cancelled = false;
    let timer: number | undefined;
    async function refresh() {
      try {
        const rows = await invoke<TerminalActivity[]>("terminal_activity");
        if (cancelled) return;
        setActivity(new Map(rows.map(row => [row.id, row])));
        setUnavailable(false);
      } catch {
        if (cancelled) return;
        setUnavailable(true);
      }
      timer = window.setTimeout(refresh, 2000);
    }
    void refresh();
    return () => { cancelled = true; window.clearTimeout(timer); };
  }, [monitor, listOpen, sessions.length]);

  useEffect(() => {
    const live = new Set(sessions.map(s => s.id));
    for (const id of seen.current.keys()) if (!live.has(id)) seen.current.delete(id);
    const next = new Set<string>();
    for (const tab of sessions) {
      if (tab.client !== "codex") continue;
      const reply = activity.get(tab.id)?.reply_id;
      if (!reply) continue;
      if (tab.id === selected && focused && !listOpen) seen.current.set(tab.id, reply);
      if (seen.current.get(tab.id) !== reply) next.add(tab.id);
    }
    setUnread(next);
  }, [sessions, activity, selected, focused, listOpen]);

  return { activity, unavailable, unread };
}

interface Transcript {
  id: string;
  messages: { id: string; role: "user" | "assistant"; text: string }[];
}

// This pane is keyed by the terminal instance. A late result cannot populate another tab.
export function ConversationPane({ sessionId, running, back }: {
  sessionId: string; running: boolean; back: () => void;
}) {
  const [data, setData] = useState<Transcript | null>();
  const [failed, setFailed] = useState(false);
  const scroll = useRef<HTMLDivElement>(null);
  const following = useRef(true);
  const [showLatest, setShowLatest] = useState(false);
  useEffect(() => {
    let cancelled = false;
    let timer: number | undefined;
    const refresh = async () => {
      try {
        const next = await invoke<Transcript | null>("codex_transcript", { sessionId });
        if (cancelled) return;
        setData(next ?? null);
        setFailed(false);
      } catch {
        if (cancelled) return;
        setData(null);
        setFailed(true);
      }
      if (running) timer = window.setTimeout(refresh, 2000);
    };
    void refresh();
    return () => { cancelled = true; window.clearTimeout(timer); };
  }, [sessionId, running]);

  const latest = data?.messages[data.messages.length - 1]?.id;
  useLayoutEffect(() => {
    if (scroll.current && following.current) scroll.current.scrollTop = scroll.current.scrollHeight;
  }, [latest]);
  useLayoutEffect(() => {
    following.current = true;
    if (scroll.current) scroll.current.scrollTop = scroll.current.scrollHeight;
    setShowLatest(false);
  }, [data?.id]);

  return <section className="conversation-pane" aria-label="Codex 只读对话">
    {data?.messages.length ? <div ref={scroll} className="conversation-log" tabIndex={0} onScroll={e => {
      const el = e.currentTarget;
      following.current = el.scrollHeight - el.scrollTop - el.clientHeight < 32;
      setShowLatest(!following.current);
    }}>
      {data.messages.map(message => <article key={message.id}>
        <strong className={message.role}>{message.role === "user" ? "你" : "Codex"}</strong>
        <div dir="auto">{message.text}</div>
      </article>)}
    </div> : <div className="terminal-empty">
      <Eye size={20} />
      <strong>{failed ? "对话读取失败" : data === undefined ? "正在读取对话…" :
        data ? "还没有可显示的消息" : "尚未确认当前会话"}</strong>
      <button onClick={back}><TerminalSquare size={14} />返回终端</button>
    </div>}
    {showLatest && <button className="icon-button latest-message" title="回到最新消息"
      onClick={() => { if (scroll.current) scroll.current.scrollTop = scroll.current.scrollHeight; }}>
      <ArrowDown size={16} />
    </button>}
  </section>;
}
