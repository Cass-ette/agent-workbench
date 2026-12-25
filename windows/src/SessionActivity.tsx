import { useChatScroll } from "./useChatScroll";
import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { invoke, isTauri } from "@tauri-apps/api/core";
import { ArrowDown, ArrowUp, Eye, TerminalSquare } from "lucide-react";
import { useChatAttachments } from "./ChatAttachments";
import { useAtFileMention } from "./ChatFileMention";
import { Reply } from "./ChatPane";
import { UserMessage } from "./ChatMarkdown";
import icon from "./assets/harness_codex.png";

export interface TerminalActivity {
  id: string;
  thread_id?: string;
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

export type StatusDotKind = "running" | "approval" | "unread" | "failed" | "ended";

export function sessionDotKind(exitCode: number | null, state: TerminalActivity | undefined, unread: boolean): StatusDotKind {
  if (exitCode !== null || state?.running === false) return unread ? "unread" : "ended";
  if (state?.phase === "awaiting_approval") return "approval";
  if (state?.phase === "failed") return "failed";
  if (unread) return "unread";
  return "running";
}

interface Tab { id: string; client: string; workspace?: string; customTitle?: string; exitCode: number | null }

export function useSessionActivity(sessions: Tab[], selected: string, listOpen: boolean, onSelectSession?: (id: string) => void) {
  const [activity, setActivity] = useState(new Map<string, TerminalActivity>());
  const [unavailable, setUnavailable] = useState(false);
  const seen = useRef(new Map<string, string>());
  const notified = useRef(new Map<string, string>());
  const selectRef = useRef(onSelectSession);
  selectRef.current = onSelectSession;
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
    for (const id of notified.current.keys()) if (!live.has(id)) notified.current.delete(id);
    const next = new Set<string>();
    for (const tab of sessions) {
      if (tab.client !== "codex") continue;
      const state = activity.get(tab.id);
      const reply = state?.reply_id;
      const isForeground = tab.id === selected && focused && !listOpen;
      if (reply) {
        if (isForeground) seen.current.set(tab.id, reply);
        if (seen.current.get(tab.id) !== reply) next.add(tab.id);
      }
      if (isForeground) {
        notified.current.delete(tab.id);
        continue;
      }
      const alertKey = state?.phase === "awaiting_approval" ? "approval"
        : state?.phase === "failed" ? "failed"
        : reply && seen.current.get(tab.id) !== reply ? `reply:${reply}` : "";
      if (alertKey && notified.current.get(tab.id) !== alertKey) {
        notified.current.set(tab.id, alertKey);
        if (typeof Notification !== "undefined" && Notification.permission === "granted") {
          try {
            const title = state?.phase === "awaiting_approval" ? "Agent 等待审批"
              : state?.phase === "failed" ? "Agent 本轮失败" : "Agent 有新回复";
            const label = tab.customTitle || tab.workspace?.split(/[\\/]/).filter(Boolean).pop() || "Codex";
            const n = new Notification(title, { body: label });
            n.onclick = () => { window.focus(); selectRef.current?.(tab.id); };
          } catch { /* Notifications may be disabled by host webview. */ }
        }
      }
    }
    setUnread(next);
  }, [sessions, activity, selected, focused, listOpen]);

  return { activity, unavailable, unread };
}

interface Transcript {
  id: string;
  phase: TerminalActivity["phase"];
  received_inputs?: string[];
  messages: { id: string; role: "user" | "assistant"; text: string }[];
}

interface Receipt { thread_id: string; input_id: string }
interface Pending extends Receipt { text: string }

// Each terminal instance owns its draft. Revalidate the thread when switching back
// from the terminal, where the TUI can change threads independently of its tab.
export function ConversationPane({ sessionId, running, active, remoteControl, model, workspace, back, inlineTerminal = false, toggleTerminal }: {
  sessionId: string; running: boolean; active: boolean; remoteControl: boolean;
  model: string; workspace?: string; back: () => void;
  inlineTerminal?: boolean; toggleTerminal?: () => void;
}) {
  const [data, setData] = useState<Transcript | null>();
  const [failed, setFailed] = useState(false);
  const [draft, setDraft] = useState("");
  const [pending, setPending] = useState<Pending>();
  const [issue, setIssue] = useState("");
  const [writing, setWriting] = useState(false);
  const [overdue, setOverdue] = useState(false);
  const field = useRef<HTMLTextAreaElement>(null);
  const submitting = useRef(false);
  const owner = useRef("");

  useEffect(() => {
    if (!running) {
      setData(undefined);
      return;
    }
    if (!active) return;
    let cancelled = false;
    let timer: number | undefined;
    const refresh = async () => {
      try {
        const next = await invoke<Transcript | null>("codex_transcript", { sessionId });
        if (cancelled) return;
        if (next && next.id !== owner.current) {
          owner.current = next.id;
          setDraft("");
          setIssue("");
          setPending(undefined);
        }
        setData(next ?? null);
        setFailed(false);
      } catch {
        if (cancelled) return;
        setData(null);
        setFailed(true);
      }
      timer = window.setTimeout(refresh, 550);
    };
    void refresh();
    return () => { cancelled = true; window.clearTimeout(timer); };
  }, [sessionId, running, active]);

  useEffect(() => {
    if (!pending) return;
    const timer = window.setTimeout(() => setOverdue(true), 15000);
    return () => window.clearTimeout(timer);
  }, [pending]);
  useEffect(() => {
    if (pending && data?.id === pending.thread_id && data.received_inputs?.includes(pending.input_id)) {
      setPending(undefined);
    }
  }, [data, pending]);

  const latest = data?.messages[data.messages.length - 1]?.id;
  const { scroll, following, followLatest, onScroll } = useChatScroll(active && running, data?.id, latest);
  useLayoutEffect(() => {
    if (!field.current) return;
    field.current.style.height = "auto";
    field.current.style.height = field.current.scrollHeight + "px";
  }, [active, draft, data?.id, inlineTerminal]);
  useEffect(() => { if (active && !inlineTerminal) field.current?.focus(); }, [active, data?.id, inlineTerminal]);

  const interrupted = data?.phase === "interrupted";
  const known = data?.phase === "completed" || data?.phase === "failed" || data?.phase === "working";
  const tooLong = draft.length > 16384 || new TextEncoder().encode(draft).length > 16384;
  const files = useChatAttachments(sessionId, active && !inlineTerminal && running && !!data?.id && !writing && !remoteControl, owner.current);
  const mention = useAtFileMention({
    workspace,
    draft,
    enabled: active && !inlineTerminal && running,
    inputRef: field,
    onChange: setDraft,
  });
  const canSend = active && !inlineTerminal && running && data?.id && known && (draft.trim() || files.labels.length > 0) && !tooLong && !files.loading &&
    !remoteControl && !pending && !writing;
  async function send() {
    if (!canSend || !data || submitting.current || !files.canSubmit()) return;
    submitting.current = true;
    setWriting(true);
    setIssue("");
    const threadId = data.id;
    const inputId = crypto.randomUUID();
    try {
      const result = await invoke<Receipt>("codex_queue_message", { sessionId, threadId, inputId, text: draft, ...files.payload });
      if (owner.current !== threadId) return;
      if (result?.thread_id !== threadId || result.input_id !== inputId) throw new Error();
      setDraft(before => before === draft ? "" : before);
      files.clear();
      setOverdue(false);
      setPending({ thread_id: threadId, input_id: inputId, text: [draft, ...files.labels].filter(Boolean).join("\n") });
      followLatest();
    } catch (e) {
      if (owner.current === threadId) setIssue(typeof e === "string" ? e : "未确认是否已排队，请先在原终端核对，避免重复发送。");
    } finally {
      submitting.current = false;
      setWriting(false);
    }
  }
  const status = writing ? "正在提交…" : tooLong ? "消息超过 16 KiB" :
    remoteControl ? "移动端正在控制" : interrupted ? "已中断，请在终端交互中继续" :
    data?.phase === "awaiting_approval" ? "请在终端交互中核对并选择" :
    !known ? "请在终端确认当前状态" : pending ? "等待原会话接收" :
    data?.phase === "working" ? "处理中 · Enter 排队" : "Enter 发送 · Shift + Enter 换行";
  return <section className="chat-pane" aria-label="终端图形对话" hidden={!active}>
    {data && running ? <>
      <div ref={scroll} className="chat-scroll" tabIndex={0} onScroll={onScroll}>
        {data.messages.length ? <div className="chat-log">
          {data.messages.map(row => row.role === "user"
            ? <UserMessage key={row.id} text={row.text} />
            : <Reply key={row.id} text={row.text} sessionId={sessionId} />)}
        </div> : <div className="chat-welcome"><img width="26" src={icon} alt="" />还没有可显示的消息</div>}
      </div>
      {!inlineTerminal && <div className="chat-bottom">
        {!following && <button className="chat-latest" title="回到最新消息" onClick={() => followLatest()}><ArrowDown size={16} /></button>}
        {issue && <p role="alert">{issue}</p>}
        {pending && <div className="chat-queue-notice" role="status">
          <div>{interrupted ? "原会话已中断，队列可能暂停。请回终端核对，勿重复发送。" :
            overdue ? "仍未收到原会话回执，请回终端核对。" : "已排队 · 等待原会话接收"}
            <p>{pending.text}</p></div>
          {(overdue || interrupted) && <button title="只收起提示，不撤回或重发消息" onClick={() => setPending(undefined)}>已核对</button>}
          <button onClick={back}>返回终端</button>
        </div>}
        <div className="chat-composer">
          {mention.popover}
          {files.strip}
          <textarea ref={field} onPaste={files.paste} value={draft} rows={1} aria-label="对话输入框" placeholder="继续当前对话…（输入 @ 引用项目文件）"
            onClick={e => mention.syncCursor(e.currentTarget)} onKeyUp={e => mention.syncCursor(e.currentTarget)}
            onChange={e => { setDraft(e.currentTarget.value); mention.syncCursor(e.currentTarget); }} onKeyDown={e => {
              if (mention.handleKeyDown(e)) return;
              if (e.key !== "Enter" || e.shiftKey || e.nativeEvent.isComposing || e.keyCode === 229) return;
              e.preventDefault();
              if (!e.repeat) void send();
            }} />
          <div>
            {files.button}
            <img width="17" src={icon} alt="" /><span>{model || "Codex"}</span>
            {(!known || remoteControl || issue) && !pending && <button className="chat-reclaim" onClick={back}>返回终端</button>}
            <small role="status">{status}</small>
            <button className="chat-submit" aria-label="发送消息" title="发送至当前终端会话" onClick={() => void send()} disabled={!canSend}><ArrowUp size={19} /></button>
          </div>
        </div>
      </div>}
    </> : <div className="terminal-empty">
      <Eye size={20} />
      <strong>{!running ? "终端已结束" : failed ? "对话读取失败" : data === undefined ? "正在读取对话…" : "尚未确认当前会话"}</strong>
      {!inlineTerminal && <button onClick={back}><TerminalSquare size={14} />返回终端</button>}
    </div>}
    {toggleTerminal && running && <div className="chat-terminal-toggle">
      <button className="chat-terminal-button" aria-expanded={inlineTerminal} onClick={toggleTerminal}>
        <TerminalSquare size={14} />{inlineTerminal ? "收起终端" : "终端交互"}
      </button>
      <span>{inlineTerminal
        ? remoteControl ? "在下方终端输入将收回移动端控制。" : "请核对下方原终端的选项，按提示确认或拒绝。"
        : "展开原终端，处理确认、拒绝和其他交互"}</span>
    </div>}
  </section>;
}
