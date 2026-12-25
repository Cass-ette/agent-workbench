import { useChatScroll } from "./useChatScroll";
import { memo, useEffect, useLayoutEffect, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { ArrowDown, ArrowUp, Check, ChevronRight, Copy, FileDiff, FilePenLine, FileText, ListChecks, Search, ShieldCheck, Square, TerminalSquare, Wrench } from "lucide-react";
import icon from "./assets/harness_codex.png";
import { useChatAttachments } from "./ChatAttachments";
import { classifyActivity, summarizeActivities, type ActivityKind } from "./ChatActivity";
import { useAtFileMention } from "./ChatFileMention";
import { ChatMarkdown, UserMessage } from "./ChatMarkdown";
import "./ChatPane.css";

type Action =
  | { action: "send"; input_id: string; text: string; attachments?: string[]; queued?: boolean }
  | { action: "stop"; turn_id: string }
  | { action: "decision"; request_id: string; allow: boolean }
  | { action: "release" };
interface Snapshot {
  session_id: string;
  thread_id: string;
  revision: string;
  turn_id: string;
  last_input_id: string;
  rejected_input_id?: string;
  phase: "starting" | "idle" | "working" | "approval" | "failed" | "interrupted";
  messages: { role: "assistant" | "user"; text: string }[];
  activities: string[];
  diff: string;
  approval?: { id: string; command: string; reason: string };
  model: string;
  error: string;
  closed: boolean;
  remote_control: boolean;
}

const phaseLabel = {
  starting: "正在连接…", idle: "Enter 发送 · Shift + Enter 换行", working: "处理中 · Enter 排队",
  approval: "等待审批", failed: "本轮失败", interrupted: "已停止",
};

function CopyButton({ text }: { text: string }) {
  const [status, setStatus] = useState("");
  useEffect(() => {
    if (!status) return;
    const timer = window.setTimeout(() => setStatus(""), 1500);
    return () => window.clearTimeout(timer);
  }, [status]);
  return <button className="chat-copy" title="复制" aria-label={status || "复制"} onClick={async () => {
    try { await navigator.clipboard.writeText(text); setStatus("已复制"); }
    catch { setStatus("请选中文字复制"); }
  }}>{status === "已复制" ? <Check size={14} /> : status || <Copy size={14} />}</button>;
}

function Code({ language, text }: { language: string; text: string }) {
  return <div className="chat-code">
    <div><span>{language}</span><CopyButton text={text} /></div>
    <pre>{language === "diff" ? text.split("\n").map((line, i) =>
      <span key={i} className={line.startsWith("+") ? "insert" : line.startsWith("-") ? "delete" : ""}>{line + "\n"}</span>
    ) : text}</pre>
  </div>;
}

export const Reply = memo(function Reply({ text, sessionId }: { text: string; sessionId?: string }) {
  return <article className="chat-reply">
    <header><img alt="" width="18" src={icon} />Codex<CopyButton text={text} /></header>
    <ChatMarkdown text={text} sessionId={sessionId} />
  </article>;
});

function ActivityIcon({ kind }: { kind: ActivityKind }) {
  switch (kind) {
    case "command": return <TerminalSquare size={13} />;
    case "edit": return <FilePenLine size={13} />;
    case "read": return <FileText size={13} />;
    case "search": return <Search size={13} />;
    default: return <Wrench size={13} />;
  }
}

const Details = memo(function Details({ activities, diff }: { activities: string[]; diff: string }) {
  const classified = activities.map(classifyActivity);
  const summaryText = summarizeActivities(classified);
  return <>
    {!!classified.length && <details className="chat-steps">
      <summary>
        <ListChecks size={16} />
        <span>本轮操作 · {classified.length}{summaryText ? `（${summaryText}）` : ""}</span>
        <ChevronRight size={14} />
      </summary>
      <ul className="chat-step-timeline">
        {classified.map((item, i) => (
          <li key={i} className={`chat-step-row kind-${item.kind}`}>
            <span className="chat-step-icon"><ActivityIcon kind={item.kind} /></span>
            <span className="chat-step-tag">{item.label}</span>
            <span className="chat-step-detail">{item.detail}</span>
          </li>
        ))}
      </ul>
    </details>}
    {!!diff && <details className="chat-diff">
      <summary><FileDiff size={16} />本轮文件改动<ChevronRight size={14} /></summary>
      <Code language="diff" text={diff} />
    </details>}
  </>;
});

// A tab owns its draft and outstanding action even while another tab is visible.
// Poll only the active one. Superseded reads cannot undo a newer write response.
export function ChatPane({ sessionId, active, running, project, workspace, model, onResume, starting }: {
  sessionId: string; active: boolean; running: boolean; project: string; workspace?: string; model: string;
  onResume?: (threadId: string, revision: string) => Promise<void>; starting?: boolean;
}) {
  const [state, setState] = useState<Snapshot>();
  const [draft, setDraft] = useState("");
  const [pending, setPending] = useState(false);
  const [offline, setOffline] = useState(false);
  const [error, setError] = useState("");
  const [stopping, setStopping] = useState("");
  const [queue, setQueue] = useState<{ id: string; text: string; attachments?: string[] }[]>([]);
  const [queuePaused, setQueuePaused] = useState(false);
  const sequence = useRef(0);
  const [refreshAfter, setRefreshAfter] = useState(0);
  const writing = useRef(false);
  const dispatchingQueue = useRef(false);
  const confirmedFailure = useRef<string | undefined>(undefined);
  const input = useRef<HTMLTextAreaElement>(null);
  const closed = !running || state?.closed === true;
  const busy = state?.phase === "working" || state?.phase === "approval";
  const tooLong = draft.length > 16384 || new TextEncoder().encode(draft).length > 16384;
  const enabled = active && !closed && !offline && !pending;
  const files = useChatAttachments(sessionId, active && !closed && !pending);
  const mention = useAtFileMention({
    workspace,
    draft,
    enabled: active && !closed,
    inputRef: input,
    onChange: setDraft,
  });
  const validDraft = enabled && !files.loading && !!state?.thread_id && !state.approval && !queuePaused &&
    (!!draft.trim() || files.labels.length > 0) && !tooLong && !draft.includes("\0");
  const canSend = validDraft && queue.length === 0 && !busy && state.phase !== "starting" && !state.turn_id;
  const canQueue = validDraft && state.phase === "working" && !state.remote_control && queue.length < 10 &&
    (!stopping || stopping !== state.turn_id);

  useEffect(() => {
    if ((!active && !queue.length) || pending || state?.closed) return;
    let cancelled = false;
    let timer: number | undefined;
    async function refresh() {
      const version = sequence.current;
      let delay = 1000;
      try {
        const next = await invoke<Snapshot>("chat_action", { sessionId, request: { action: "state" } });
        if (cancelled || version !== sequence.current) return;
        if (next.session_id !== sessionId) throw new Error();
        setState(before => before?.revision === next.revision && before.remote_control === next.remote_control ? before : next);
        setOffline(false);
        if (next.closed) return;
        if (next.phase === "starting" || next.phase === "working") delay = 150;
      } catch {
        if (cancelled || version !== sequence.current) return;
        setOffline(true);
        if (queue.length) setQueuePaused(true);
      }
      if (running) timer = window.setTimeout(refresh, delay);
    }
    void refresh();
    return () => { cancelled = true; window.clearTimeout(timer); };
  }, [sessionId, active, running, pending, state?.closed, refreshAfter, queue.length]);

  async function act(request: Action, preserveDraft = false): Promise<boolean> {
    if ((!enabled && !(preserveDraft && !closed && !offline && !pending)) || writing.current || !state) return false;
    writing.current = true;
    ++sequence.current;
    setPending(true);
    setError("");
    try {
      const result = await invoke<Snapshot>("chat_action", { sessionId, request });
      if (result.session_id !== sessionId) throw new Error();
      setState(result);
      if (request.action === "send") {
        if (result.last_input_id !== request.input_id) throw new Error();
        if (!preserveDraft) {
          files.clear();
          setDraft(value => value === request.text ? "" : value);
        }
        followLatest();
      }
      if (request.action === "stop") setStopping(request.turn_id);
      return true;
    } catch (reason) {
      setError(typeof reason === "string" && request.action === "send" && request.attachments ? reason : "未能确认操作结果，请先核对当前对话。");
      return false;
    } finally {
      writing.current = false;
      setRefreshAfter(sequence.current);
      setPending(false);
    }
  }

  function send() {
    if (!canSend) {
      if (canQueue) enqueue();
      return;
    }
    if (!files.canSubmit()) return;
    void act({ action: "send", input_id: crypto.randomUUID(), text: draft, ...files.payload });
    input.current?.focus();
  }
  function enqueue(interrupt = false) {
    if (!canQueue || writing.current || !files.canSubmit() || (interrupt && !state.turn_id)) return;
    const item = { id: crypto.randomUUID(), text: draft, ...files.payload };
    setQueue(current => interrupt ? [item, ...current] : [...current, item]);
    setDraft("");
    files.clear();
    if (interrupt) void act({ action: "stop", turn_id: state.turn_id }).then(ok => {
      if (!ok) setQueuePaused(true);
    });
    input.current?.focus();
  }
  useEffect(() => {
    const item = queue[0];
    if (!item || !state || pending || offline || closed || writing.current || dispatchingQueue.current) return;
    if (state.last_input_id === item.id) {
      setQueue(current => current.filter(value => value.id !== item.id));
      if (queue.length === 1) setQueuePaused(false);
      return;
    }
    if (state.remote_control || state.phase === "failed" && confirmedFailure.current !== state.revision || state.rejected_input_id === item.id ||
        state.turn_id && state.turn_id === stopping && state.error) {
      setQueuePaused(true);
      return;
    }
    if (queuePaused || state.turn_id || state.approval || !["idle", "interrupted", "failed"].includes(state.phase)) return;
    dispatchingQueue.current = true;
    void act({ action: "send", input_id: item.id, text: item.text, attachments: item.attachments, queued: true }, true).then(ok => {
      dispatchingQueue.current = false;
      if (ok) setQueue(current => current.filter(value => value.id !== item.id));
      else setQueuePaused(true);
    });
  }, [pending, offline, closed, queue, queuePaused, state, stopping]);
  useLayoutEffect(() => {
    const field = input.current;
    if (!active || !field) return;
    field.style.height = "auto";
    field.style.height = field.scrollHeight + "px";
  }, [active, draft]);
  const { scroll, following, followLatest, onScroll } = useChatScroll(active, state?.thread_id, state?.revision);
  useEffect(() => { if (active) input.current?.focus(); }, [active]);

  const approval = state?.approval;
  const resumeIssue = !enabled || starting || !state?.thread_id ? "等待会话就绪" :
    state.remote_control ? "请先收回移动端控制" :
    busy || approval || state.turn_id || state.phase === "starting" ? "请先处理审批并等本轮结束" :
    queue.length ? "请先处理排队消息" :
    draft || files.loading || files.labels.length ? "请先处理草稿和附件" :
    !state.messages.length ? "请先完成一轮对话" : "";
  const issue = error || state?.error || (offline && !closed ? "暂时无法同步对话，正在重试。" : "");
  const interrupted = !!stopping && stopping === state?.turn_id && !state.error;
  const status = closed ? "对话已结束" : tooLong ? "消息超过 16 KiB" : interrupted ? "正在停止…" : phaseLabel[state?.phase ?? "starting"];
  return <section className="chat-pane" aria-label="Codex 图形对话" hidden={!active}>
    <div className="chat-scroll" ref={scroll} onScroll={onScroll}>
      {state?.messages.length ? <div className="chat-log">
        {state.messages.map((row, i) => row.role === "user"
          ? <UserMessage key={i} text={row.text} />
          : <Reply key={i} text={row.text} sessionId={sessionId} />)}
        <Details key={state.last_input_id} activities={state.activities} diff={state.diff} />
      </div> : <div className="chat-welcome"><img width="26" src={icon} alt="" />在 {project} 中开始对话</div>}
    </div>

    <div className="chat-bottom">
      {!following && <button className="chat-latest" title="回到最新消息" onClick={() => followLatest()}><ArrowDown size={16} /></button>}
      {approval && !closed && <section key={approval.id} className="chat-approval" aria-label="本次审批">
        <strong><ShieldCheck size={16} />允许这次操作吗？</strong>
        <pre>{approval.command}</pre>
        {approval.reason && <p>{approval.reason}</p>}
        <div>
          <button disabled={!enabled} className="secondary-button" onClick={() =>
            void act({ action: "decision", request_id: approval.id, allow: false })}>拒绝</button>
          <button disabled={!enabled} className="primary-button" onClick={() =>
            void act({ action: "decision", request_id: approval.id, allow: true })}>仅允许这一次</button>
        </div>
      </section>}
      {issue && <p role="alert">{issue}</p>}
      {queue.length > 0 && <aside className="chat-queue" aria-label="排队消息">
        <div><strong>{queuePaused ? "队列暂停" : "排队中"} · {queue.length}/10</strong>
          {queuePaused && <button disabled={!enabled || state?.remote_control} onClick={() => { confirmedFailure.current = state?.revision; setQueuePaused(false); }}>核对后继续</button>}</div>
        {queue.map(item => <div key={item.id}><span>{item.text || "附件"}</span>
          {item.attachments?.length ? <small>{item.attachments.length} 个附件</small> : null}
          <button disabled={pending && queue[0]?.id === item.id} onClick={() => {
            setQueue(current => current.filter(value => value.id !== item.id));
            if (queue.length === 1) setQueuePaused(false);
          }}>移除</button></div>)}
      </aside>}
      <div className="chat-composer">
        {mention.popover}
        {files.strip}
        <textarea ref={input} onPaste={files.paste} value={draft} rows={1} aria-label="对话输入框" placeholder={closed ? "对话已结束" : state?.messages.length ? "继续对话…（输入 @ 引用项目文件）" : "想完成什么？（输入 @ 引用项目文件）"}
          disabled={closed} onClick={e => mention.syncCursor(e.currentTarget)} onKeyUp={e => mention.syncCursor(e.currentTarget)}
          onChange={e => { setDraft(e.currentTarget.value); mention.syncCursor(e.currentTarget); }} onKeyDown={e => {
            if (mention.handleKeyDown(e)) return;
            if (e.key !== "Enter" || e.shiftKey || e.nativeEvent.isComposing || e.keyCode === 229) return;
            e.preventDefault();
            if (!e.repeat) send();
          }} />
        <div>
          {files.button}
          <img width="17" src={icon} alt="" /><span>{state?.model || model}</span>
          {onResume && !closed && <button className="chat-terminal-button" title={resumeIssue || "关闭图形进程并按原配置恢复同一条对话"}
            disabled={!!resumeIssue} onClick={() => {
              if (state && !resumeIssue && !writing.current && files.canSubmit()) void onResume(state.thread_id, state.revision);
            }}><TerminalSquare size={14} />转到终端</button>}
          {state?.remote_control && !closed && <button className="chat-reclaim" disabled={!enabled}
            title="移动端正在控制此会话。在电脑上操作也会收回控制。" onClick={() => void act({ action: "release" })}>收回控制</button>}
          <small role="status">{status}</small>
          {busy && !closed && state?.turn_id && canQueue &&
            <button className="chat-interrupt-send" onClick={() => enqueue(true)}>停止并发送</button>}
          {busy && !closed ? <>
            <button className="chat-submit" aria-label="停止本轮" title="停止本轮并保留会话"
              disabled={!enabled || !state.turn_id || interrupted}
              onClick={() => { if (queue.length) setQueuePaused(true); void act({ action: "stop", turn_id: state.turn_id }); }}><Square size={13} fill="currentColor" /></button>
            <button className="chat-submit" aria-label="排队发送" title="本轮结束后自动发送" onClick={send} disabled={!canQueue}><ArrowUp size={19} /></button>
          </> : <button className="chat-submit" aria-label="发送消息" title="发送消息" onClick={send} disabled={!canSend}><ArrowUp size={19} /></button>}
        </div>
      </div>
    </div>
  </section>;
}
