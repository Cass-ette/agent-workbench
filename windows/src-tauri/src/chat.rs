//! A graphical tab owns a Codex app-server over pipes. No PTY or model calls here.
//! Only the actions below are shared with the web view and the paired SSH client.
use crate::{
    AgentPermission, AppState, ExitNotice, StartTerminalRequest, TerminalInfo, history, official,
    reasoning, remote::Replay, tools,
};
use serde::Serialize;
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet, VecDeque},
    io::{BufRead, BufReader, Read, Write},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::{
        Arc, Mutex,
        mpsc::{SyncSender, sync_channel},
    },
    thread,
    time::{Duration, Instant},
};
use tauri::{Emitter, Manager};
use uuid::Uuid;

const CLOSED: &str = "图形对话已结束，请检查 Codex CLI 版本和运行环境。";
type Result<T> = std::result::Result<T, String>;

#[derive(Serialize)]
struct Message {
    #[serde(skip)]
    item: String,
    role: &'static str,
    text: String,
}
#[derive(Serialize)]
struct Approval {
    #[serde(skip)]
    server_id: Value,
    id: String,
    command: String,
    reason: String,
}

struct Chat {
    output: SyncSender<Value>,
    permission: AgentPermission,
    start: Value,
    revision: u64,
    phase: &'static str,
    error: &'static str,
    closed: bool,
    model: String,
    thread_id: String,
    turn_id: String,
    finished_turn: String,
    last_input_id: String,
    accepted: HashSet<Uuid>,
    messages: VecDeque<Message>,
    activities: VecDeque<String>,
    changes: HashMap<String, String>,
    diff: String,
    approvals: VecDeque<Approval>,
    early: Vec<Value>,
    pending: HashMap<u64, &'static str>,
    seq: u64,
    deadline: Option<Instant>,
    lease: Replay,
    reply: Option<String>,
}

fn text<'a>(value: &'a Value, field: &str) -> &'a str {
    value[field].as_str().unwrap_or_default()
}

fn clip(s: &str, limit: usize) -> String {
    if s.len() <= limit {
        s.into()
    } else {
        let mut end = limit;
        while !s.is_char_boundary(end) {
            end -= 1;
        }
        format!("{}\n…（仅显示部分内容）", &s[..end])
    }
}

impl Chat {
    fn new(
        output: SyncSender<Value>,
        permission: AgentPermission,
        workspace: &Path,
        model: &str,
    ) -> Self {
        let full = matches!(
            permission,
            AgentPermission::Full | AgentPermission::Dangerous
        );
        let mut start = json!({"cwd":workspace, "ephemeral":false, "approvalsReviewer":"user",
            "approvalPolicy": if matches!(permission,AgentPermission::Dangerous) {"never"} else {"on-request"},
            "sandbox":if full {"danger-full-access"} else {"workspace-write"}});
        if !model.is_empty() {
            start["model"] = json!(model);
        }
        Self {
            output,
            permission,
            start,
            revision: 0,
            phase: "starting",
            error: "",
            closed: false,
            thread_id: String::new(),
            turn_id: String::new(),
            finished_turn: String::new(),
            model: model.into(),
            last_input_id: String::new(),
            accepted: HashSet::new(),
            messages: VecDeque::new(),
            activities: VecDeque::new(),
            changes: HashMap::new(),
            diff: String::new(),
            approvals: VecDeque::new(),
            early: Vec::new(),
            pending: HashMap::new(),
            seq: 0,
            deadline: None,
            lease: Replay::opened(),
            reply: None,
        }
    }
    fn touch(&mut self) {
        self.revision += 1;
        self.lease.note_activity();
    }
    fn fail(&mut self, message: &'static str) {
        self.closed = true;
        self.phase = "failed";
        self.error = message;
        self.approvals.clear();
        self.turn_id.clear();
        self.lease.release();
        self.touch();
    }
    fn write(&mut self, packet: Value) -> Result<()> {
        self.output.try_send(packet).map_err(|_| {
            self.fail(CLOSED);
            CLOSED.to_owned()
        })
    }
    fn call(&mut self, method: &'static str, params: Value) -> Result<()> {
        self.seq += 1;
        self.pending.insert(self.seq, method);
        if method != "turn/interrupt" {
            self.deadline = Some(Instant::now() + Duration::from_secs(60));
        }
        self.write(json!({"id":self.seq,"method":method,"params":params}))
    }
    fn activity(&mut self, label: &str) {
        if self.activities.len() >= 40 {
            self.activities.pop_front();
        }
        self.activities.push_back(clip(label, 640));
    }
    fn message(&mut self, role: &'static str, item: &str, text: &str, replace: bool) {
        let key = format!("{}:{item}", self.turn_id);
        if let Some(row) = self
            .messages
            .iter_mut()
            .find(|m| m.item == key && m.role == role)
        {
            if replace {
                row.text = clip(text, 96000);
            } else if row.text.len() < 96000 {
                row.text.push_str(text);
                if row.text.len() > 96000 {
                    row.text = clip(&row.text, 96000);
                }
            }
        } else {
            self.messages.push_back(Message {
                role,
                item: key,
                text: clip(text, 96000),
            });
        }
        let mut total = self.messages.iter().map(|m| m.text.len()).sum::<usize>();
        while self.messages.len() > 64 || total > 160000 {
            if let Some(row) = self.messages.pop_front() {
                total -= row.text.len();
            } else {
                break;
            }
        }
    }
    fn snapshot(&mut self, id: &str, client: Option<&str>) -> Value {
        let can_write =
            client.is_none() || self.lease.snapshot(0, client.unwrap_or(""))["can_write"] == true;
        let mut state = json!({"session_id":id,"can_write":can_write && !self.closed,
            "remote_control":self.lease.has_remote_control(),"phase":self.phase,"turn_id":self.turn_id,
            "messages":self.messages,"activities":self.activities,"error":self.error,
            "diff":self.diff,"model":self.model,"thread_id":self.thread_id,
            "revision":self.revision.to_string(),"last_input_id":self.last_input_id,"closed":self.closed});
        if let Some(approval) = self.approvals.front() {
            state["approval"] = json!(approval);
        }
        state
    }
    fn decide(&mut self, allow: bool) -> Result<()> {
        let request = self.approvals.pop_front().ok_or("审批已失效")?;
        self.write(json!({"id":request.server_id,"result":{"decision":if allow {"accept"} else {"decline"}}}))?;
        self.activity(if allow {
            "已允许本次操作"
        } else {
            "已拒绝本次操作"
        });
        if self.approvals.is_empty() {
            self.phase = "working";
        }
        Ok(())
    }
    fn action(&mut self, request: &Value, client: Option<&str>) -> Result<()> {
        let action = text(request, "action");
        if action == "state" {
            return Ok(());
        }
        if self.closed {
            return Err(CLOSED.into());
        }
        match (action, client) {
            ("claim", Some(owner)) => self.lease.claim(owner),
            ("release", Some(owner)) => self.lease.detach(owner),
            ("release", None) => self.lease.release(),
            ("send" | "stop" | "decision", _) => {
                if let Some(owner) = client {
                    self.lease.require_control(owner, None)?;
                }
                match action {
                    "send" => {
                        // A queued desktop message may race a mobile claim between two polls.
                        if client.is_none() && request["queued"] == true && self.lease.has_remote_control() {
                            return Err("移动端已接管，队列暂停。".into());
                        }
                        let id = text(request, "input_id");
                        let key = Uuid::parse_str(id).map_err(|_| "消息标识无效")?;
                        if self.accepted.contains(&key) {
                            return Ok(());
                        }
                        let prompt = text(request, "text");
                        let paths: Vec<String> = match request.get("attachments") {
                            Some(value) => {
                                serde_json::from_value(value.clone()).map_err(|_| "附件列表无效")?
                            }
                            None => Vec::new(),
                        };
                        let (input, visible) =
                            crate::chat_attachments::prepare(prompt, &paths, false)?;
                        if self.thread_id.is_empty()
                            || !matches!(self.phase, "idle" | "interrupted" | "failed")
                        {
                            return Err("请等待本轮结束".into());
                        }
                        self.call(
                            "turn/start",
                            json!({"threadId":self.thread_id,"input":input}),
                        )?;
                        self.accepted.insert(key);
                        self.last_input_id = id.into();
                        self.finished_turn.clear();
                        self.phase = "working";
                        self.error = "";
                        self.diff.clear();
                        self.activities.clear();
                        self.message("user", id, &visible, true);
                    }
                    "stop" => {
                        if self.turn_id.is_empty()
                            || text(request, "turn_id") != self.turn_id
                            || self.pending.values().any(|m| *m == "turn/interrupt")
                        {
                            return Err("轮次已变化或正在停止".into());
                        }
                        self.call(
                            "turn/interrupt",
                            json!({"threadId":self.thread_id,"turnId":self.turn_id}),
                        )?;
                        while !self.approvals.is_empty() {
                            self.decide(false)?;
                        }
                    }
                    _ => {
                        let allow = request["allow"].as_bool().ok_or("审批操作无效")?;
                        if self
                            .approvals
                            .front()
                            .is_none_or(|p| p.id != text(request, "request_id"))
                        {
                            return Err("审批已失效".into());
                        }
                        self.decide(allow)?;
                    }
                }
                if client.is_none() {
                    self.lease.release();
                }
            }
            _ => return Err("不支持此对话操作".into()),
        }
        self.touch();
        Ok(())
    }

    fn response(&mut self, packet: &Value) -> Result<()> {
        let id = packet["id"].as_u64().ok_or(CLOSED)?;
        let Some(op) = self.pending.remove(&id) else {
            return Ok(());
        };
        if op != "turn/interrupt" {
            self.deadline = None;
        }
        let result = &packet["result"];
        if packet.get("error").is_some() {
            match op {
                "turn/interrupt" => self.error = "未能停止，请检查本轮状态。",
                "turn/start" => {
                    self.phase = "failed";
                    self.early.clear();
                    self.error = "无法开始本轮，请检查模型和账号。";
                }
                _ => self.fail("请检查 Codex CLI 版本和启动配置。"),
            }
            return Ok(());
        }
        match op {
            "initialize" => {
                self.write(json!({"method":"initialized","params":{}}))?;
                self.call("thread/start", self.start.clone())?;
            }
            "thread/start" => {
                let policy = &result["sandbox"];
                let valid = match self.permission {
                    AgentPermission::Full | AgentPermission::Dangerous => {
                        policy["type"] == "dangerFullAccess"
                    }
                    _ => {
                        policy["type"] == "workspaceWrite"
                            && policy["networkAccess"]
                                == matches!(self.permission, AgentPermission::Standard)
                    }
                };
                if !valid
                    || result["approvalPolicy"] != self.start["approvalPolicy"]
                    || result.get("approvalsReviewer").is_some_and(|r| r != "user")
                {
                    self.fail("Codex 返回的权限与所选设置不一致，已停止。");
                    return Ok(());
                }
                self.model = text(result, "model").into();
                self.thread_id = text(&result["thread"], "id").into();
                if self.thread_id.is_empty() {
                    return Err(CLOSED.into());
                }
                self.phase = "idle";
            }
            "turn/start" => {
                self.turn_id = text(&result["turn"], "id").into();
                if self.turn_id.is_empty() {
                    return Err(CLOSED.into());
                }
                for event in std::mem::take(&mut self.early) {
                    self.receive(event)?;
                }
            }
            _ => {}
        }
        Ok(())
    }
    fn request(&mut self, method: &str, id: &Value, p: &Value, current: bool) -> Result<()> {
        let mut reason = text(p, "reason").to_owned();
        let command = match method {
            "item/commandExecution/requestApproval" => {
                if let Some(cwd) = p["cwd"].as_str() {
                    reason = format!("目录 {cwd}\n{reason}");
                }
                if let Some(net) = p.get("networkApprovalContext").filter(|n| !n.is_null()) {
                    reason = format!("网络访问 {net}\n{reason}");
                }
                text(p, "command").to_owned()
            }
            "item/fileChange/requestApproval" => {
                let mut paths = self
                    .changes
                    .get(text(p, "itemId"))
                    .cloned()
                    .unwrap_or_default();
                if let Some(root) = p["grantRoot"].as_str().filter(|s| !s.is_empty()) {
                    paths.push_str(&format!("\n授权目录 {root}"));
                }
                if paths.is_empty() {
                    paths
                } else {
                    format!("修改文件\n{paths}")
                }
            }
            _ => {
                if current {
                    self.activity("此交互需在终端中处理，图形对话已拒绝");
                }
                return self.write(json!({"id":id,"error":{"code":-32601,"message":"Unsupported workbench request"}}));
            }
        };
        if !current
            || command.is_empty()
            || command.len() + reason.len() > 16384
            || self.approvals.len() >= 16
            || self.pending.values().any(|m| *m == "turn/interrupt")
        {
            if current {
                self.activity("操作信息不完整或请求已失效，已拒绝");
            }
            return self.write(json!({"id":id,"result":{"decision":"decline"}}));
        }
        self.approvals.push_back(Approval {
            server_id: id.clone(),
            id: Uuid::new_v4().to_string(),
            command,
            reason,
        });
        self.phase = "approval";
        Ok(())
    }
    fn item(&mut self, item: &Value, started: bool) {
        let id = text(item, "id");
        match text(item, "type") {
            "agentMessage" if !started => {
                self.message("assistant", id, text(item, "text"), true);
                self.reply = Some(Uuid::new_v4().to_string());
            }
            "commandExecution" if started => {
                self.activity(&format!("执行命令 {}", text(item, "command")))
            }
            "commandExecution" if matches!(text(item, "status"), "failed" | "declined") => {
                self.activity("命令未完成")
            }
            "fileChange" => {
                let paths = item["changes"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .map(|v| text(v, "path"))
                    .collect::<Vec<_>>()
                    .join("\n");
                self.activity(&format!("文件操作 {paths}"));
                if started && paths.len() <= 16384 && self.changes.len() < 64 {
                    self.changes.insert(id.into(), paths);
                } else {
                    self.changes.remove(id);
                }
            }
            "mcpToolCall" | "collabAgentToolCall" if started => {
                self.activity(&format!("调用工具 {}", text(item, "tool")))
            }
            "webSearch" if started => self.activity(&format!("搜索 {}", text(item, "query"))),
            _ => {}
        }
    }

    fn receive(&mut self, packet: Value) -> Result<()> {
        if self.closed {
            return Ok(());
        }
        let Some(method) = packet["method"].as_str() else {
            self.touch();
            return self.response(&packet);
        };
        let p = &packet["params"];
        let active = !self.thread_id.is_empty()
            && text(p, "threadId") == self.thread_id
            && matches!(self.phase, "working" | "approval");
        if active && self.turn_id.is_empty() {
            if self.early.len() >= 256 {
                return Err(CLOSED.into());
            }
            self.early.push(packet);
            return Ok(());
        }
        let turn = p["turn"]["id"]
            .as_str()
            .unwrap_or_else(|| text(p, "turnId"));
        let current = active && !turn.is_empty() && turn == self.turn_id;
        if let Some(id) = packet.get("id") {
            self.request(method, id, p, current)?;
        } else if active && method == "serverRequest/resolved" {
            self.approvals.retain(|req| req.server_id != p["requestId"]);
            if self.approvals.is_empty() {
                self.phase = "working";
            }
        } else if current {
            match method {
                "turn/completed" => {
                    self.phase = match text(&p["turn"], "status") {
                        "completed" => "idle",
                        "interrupted" => "interrupted",
                        _ => "failed",
                    };
                    self.error = if self.phase == "failed" {
                        "本轮失败，请检查网络、登录状态和模型可用性。"
                    } else {
                        ""
                    };
                    self.finished_turn = std::mem::take(&mut self.turn_id);
                    self.approvals.clear();
                    self.changes.clear();
                }
                "turn/diff/updated" => self.diff = clip(text(p, "diff"), 64000),
                "item/agentMessage/delta" => {
                    self.message("assistant", text(p, "itemId"), text(p, "delta"), false)
                }
                "item/started" | "item/completed" => {
                    self.item(&p["item"], method == "item/started")
                }
                _ => return Ok(()),
            }
        } else {
            return Ok(());
        }
        self.touch();
        Ok(())
    }
}

pub(super) struct Session {
    pub(super) external: crate::external_resume::Guards,
    info: TerminalInfo,
    home: PathBuf,
    reasoning_effort: Option<String>,
    profile_id: String,
    inner: Mutex<Chat>,
    #[cfg(windows)]
    job: Mutex<crate::terminal_job::TerminalJob>,
    #[cfg(not(windows))]
    killer: Mutex<Box<dyn portable_pty::ChildKiller + Send + Sync>>,
    exited: std::sync::atomic::AtomicBool,
}

impl Session {
    pub(super) fn external_target(&self) -> Result<(String, PathBuf, PathBuf)> {
        let state = self.inner.lock().map_err(|_| CLOSED)?;
        if state.closed || !self.running() || state.thread_id.is_empty() {
            return Err("尚未确认图形对话，请先完成一轮消息。".into());
        }
        Ok((state.thread_id.clone(), self.home.clone(), PathBuf::from(&self.info.workspace)))
    }
    pub fn stop(&self) -> Result<()> {
        if !self.running() {
            return Ok(());
        }
        #[cfg(windows)]
        let result = self.job.lock().map_err(|_| CLOSED)?.terminate_and_wait();
        #[cfg(not(windows))]
        let result = self.killer.lock().map_err(|_| CLOSED)?.kill();
        result.map_err(|_| "无法确认图形对话已停止。".into())
    }
    pub fn running(&self) -> bool {
        !self.exited.load(std::sync::atomic::Ordering::Acquire)
    }
    pub(super) fn require_upload_control(&self, owner: &str) -> Result<()> {
        let mut chat = self.inner.lock().map_err(|_| CLOSED)?;
        if chat.closed || !self.running() {
            return Err(CLOSED.into());
        }
        chat.lease.require_control(owner, None)?;
        Ok(())
    }

    pub fn detach(&self, id: &str) {
        if let Ok(mut chat) = self.inner.lock() { chat.lease.detach(id); }
    }
    pub fn release(&self) {
        if let Ok(mut chat) = self.inner.lock() {
            chat.lease.release();
        }
    }
    pub fn annotate(&self, row: &mut Value) {
        if let Ok(chat) = self.inner.lock() {
            row["phase"] = json!(match chat.phase {
                "starting" => "unknown",
                "idle" if chat.messages.is_empty() => "unknown",
                "idle" => "completed",
                "approval" => "awaiting_approval",
                phase => phase,
            });
            row["last_activity"] = json!(chat.lease.last_activity);
            row["remote_control"] = json!(chat.lease.has_remote_control());
            if let Some(reply) = &chat.reply {
                row["reply_id"] = json!(reply);
            }
        }
    }
}

// The webview supplies only the identities it is looking at. In particular it
// cannot supply an alternate profile, history reference, or permission mode.
pub(super) struct Handoff {
    session: Arc<Session>,
    thread_id: String,
    revision: String,
}

impl Chat {
    fn can_handoff(&self, thread_id: &str, revision: &str) -> bool {
        !self.closed
            && !self.finished_turn.is_empty()
            && matches!(self.phase, "idle" | "interrupted" | "failed")
            && self.thread_id == thread_id
            && self.revision.to_string() == revision
            && self.turn_id.is_empty()
            && self.approvals.is_empty()
            && self.pending.is_empty()
            && !self.lease.has_remote_control()
    }
}

impl Handoff {
    pub(super) fn source(&self, root: &Path) -> Result<history::Conversation> {
        let session = &self.session;
        let workspace = Path::new(&session.info.workspace);
        let mut rows = history::scan_workspace(root, workspace)
            .into_iter()
            .filter(|row| {
                row.client == "codex" && row.home == session.home && row.id == self.thread_id
            });
        let row = rows.next().ok_or("尚未找到已保存的对话，请稍后再试。")?;
        if rows.next().is_some()
            || row.scope != session.info.scope
            || row.profile_id != session.profile_id
            || (row.scope == "workbench"
                && (row.key_fingerprint.is_empty() || row.configured_model != session.info.model))
        {
            return Err("无法确认唯一的原会话和调用配置，已取消切换。".into());
        }
        Ok(row)
    }

    // Called only after the normal account, profile and launcher preflight,
    // while the launch lock is held. Refuse changes made since confirmation.
    pub(super) fn stop(self, state: &AppState, row: &history::Conversation) -> Result<()> {
        let session = &self.session;
        let mut reader = crate::transcript::Reader::default();
        reader.read(&row.source, &self.thread_id)?;
        let mut sessions = state.chats.lock().map_err(|_| CLOSED)?;
        if !sessions
            .get(&session.info.id)
            .is_some_and(|s| Arc::ptr_eq(s, session))
            || !session.running()
        {
            return Err(CLOSED.into());
        }
        let mut chat = session.inner.lock().map_err(|_| CLOSED)?;
        if !chat.can_handoff(&self.thread_id, &self.revision)
            || reader.finished_turn() != Some(&chat.finished_turn)
        {
            return Err("会话状态已变化或最近一轮尚未保存，请刷新后重试。".into());
        }
        // On Windows this waits for all processes in the job. Keep the action
        // mutex until closed so even a concurrent phone request cannot race it.
        session.stop()?;
        chat.fail("图形进程已关闭，可从对话历史按原配置恢复。");
        sessions.remove(&session.info.id);
        Ok(())
    }
}

#[tauri::command(async)]
pub(super) fn resume_chat_in_terminal(
    state: tauri::State<'_, AppState>,
    app: tauri::AppHandle,
    session_id: String,
    thread_id: String,
    revision: String,
) -> Result<TerminalInfo> {
    let session = state
        .chats
        .lock()
        .map_err(|_| CLOSED)?
        .get(&session_id)
        .cloned()
        .ok_or(CLOSED)?;
    let permission_mode = {
        let chat = session.inner.lock().map_err(|_| CLOSED)?;
        if !chat.can_handoff(&thread_id, &revision) {
            return Err("请等待当前任务和审批结束，收回控制后再切换。".into());
        }
        chat.permission
    };
    let request = StartTerminalRequest {
        chat: false,
        client: "codex".into(),
        profile_id: session.profile_id.clone(),
        workspace: session.info.workspace.clone(),
        model: String::new(),
        session_mode: "resume".into(),
        history_action: Some("original".into()),
        history_id: Some(thread_id.clone()),
        history_ref: None,
        confirmed_gateway: None,
        permission_mode,
        reasoning_effort: session.reasoning_effort.clone(),
        agy_protocol: None,
    };
    crate::start_terminal_inner(
        request,
        app,
        state,
        Some(Handoff {
            session,
            thread_id,
            revision,
        }),
        None,
    )
}

pub(super) fn running(
    state: &AppState,
    entry: &history::Conversation,
) -> Result<Option<TerminalInfo>> {
    if entry.client != "codex" {
        return Ok(None);
    }
    let chats = state.chats.lock().map_err(|_| CLOSED)?;
    for chat in chats.values() {
        if chat.running()
            && chat.home == entry.home
            && chat.inner.lock().map_err(|_| CLOSED)?.thread_id == entry.id
        {
            return Ok(Some(chat.info.clone()));
        }
    }
    Ok(None)
}

#[tauri::command]
pub(super) fn chat_action(
    state: tauri::State<'_, AppState>,
    session_id: String,
    request: Value,
) -> Result<Value> {
    action(&state, &session_id, &request, None)
}

pub(super) fn action(
    state: &AppState,
    id: &str,
    request: &Value,
    client: Option<&str>,
) -> Result<Value> {
    let session = state
        .chats
        .lock()
        .map_err(|_| CLOSED)?
        .get(id)
        .cloned()
        .ok_or(CLOSED)?;
    let mut chat = session.inner.lock().map_err(|_| CLOSED)?;
    chat.action(request, client)?;
    let viewer = request["action"] == "state" && request["read_only"] == true;
    Ok(chat.snapshot(id, if viewer && client.is_some() { Some("") } else { client }))
}

// Start the workbench in helper mode. The helper waits for job assignment
// before starting the CLI, which inherits the pipes without a shell relay.
pub(super) fn command(
    context: &official::Context,
    workspace: &Path,
    key: Option<&str>,
    options: Vec<String>,
    gate: &str,
) -> std::io::Result<Command> {
    let mut args = vec![
        "app-server".to_owned(),
        "--listen".into(),
        "stdio://".into(),
    ];
    args.extend(options);
    let mut command = Command::new(std::env::current_exe()?);
    command
        .env_clear()
        .envs(context.env.iter().cloned())
        .current_dir(workspace)
        .arg("--chat-child")
        .env("WORKBENCH_CHAT_GATE", gate)
        .env("WORKBENCH_CHAT_CLI", &context.cli)
        .env("WORKBENCH_CHAT_ARGS", json!(args).to_string())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    if let Some(value) = key {
        command.env("WORKBENCH_GATEWAY_KEY", value);
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(windows_sys::Win32::System::Threading::CREATE_NO_WINDOW);
    }
    Ok(command)
}

fn read_events(output: impl Read, session: &Session) -> Result<()> {
    let mut reader = BufReader::new(output);
    let mut line = Vec::new();
    loop {
        line.clear();
        reader
            .by_ref()
            .take(32 * 1024 * 1024)
            .read_until(b'\n', &mut line)
            .map_err(|_| CLOSED)?;
        if !line.ends_with(b"\n") {
            return Err(CLOSED.into());
        }
        let packet = serde_json::from_slice(&line).map_err(|_| CLOSED)?;
        let mut chat = session.inner.lock().map_err(|_| CLOSED)?;
        chat.receive(packet)?;
        if chat.closed {
            return Ok(());
        }
    }
}

pub(super) fn launch(
    root: &Path,
    workspace: &Path,
    request: StartTerminalRequest,
    context: official::Context,
    key: Option<String>,
    app: tauri::AppHandle,
    state: &AppState,
) -> Result<TerminalInfo> {
    let official = key.is_none();
    let info = TerminalInfo {
        chat: true,
        id: Uuid::new_v4().to_string(),
        client: "codex".into(),
        workspace: workspace.display().to_string(),
        title: if official {
            "Codex · 官方账号 · 对话".into()
        } else {
            format!("Codex · {} · 对话", request.model)
        },
        scope: if official { "official" } else { "workbench" }.into(),
        model: if official {
            "官方默认".into()
        } else {
            request.model.clone()
        },
        history_ref: None,
    };
    let permission = request.permission_mode;
    let mut options = reasoning::args("codex", request.reasoning_effort.as_deref())?;
    options.extend(tools::apply(
        &root.join("tools/codex"),
        &context.home,
        "codex",
    )?);
    options.extend([
        "-c".to_owned(),
        format!(
            "sandbox_workspace_write.network_access={}",
            !matches!(permission, AgentPermission::Restricted)
        ),
    ]);
    let (tx, rx) = sync_channel(32);
    let mut chat = Chat::new(tx, permission, workspace, &request.model);
    chat.call(
        "initialize",
        json!({"clientInfo":{"name":"agent_workbench","title":"Agent Workbench","version":"1.0"}}),
    )?;
    #[cfg(windows)]
    let job = crate::terminal_job::TerminalJob::new().map_err(|_| "无法创建图形对话进程组")?;
    #[cfg(windows)]
    let gate = job.gate_name().to_owned();
    #[cfg(not(windows))]
    let gate = String::new();
    if official {
        options.splice(..0, official::FLAGS.iter().map(|s| s.to_string()));
    }
    let mut child = command(&context, workspace, key.as_deref(), options, &gate)
        .map_err(|_| "找不到工作台程序")?
        .spawn()
        .map_err(|_| "无法启动 Codex 图形对话")?;
    #[cfg(windows)]
    if job.attach(&child).is_err() {
        let _ = child.kill();
        let _ = child.wait();
        return Err("图形对话进程未能进入工作台进程组".into());
    }
    let mut input = child.stdin.take().ok_or(CLOSED)?;
    let output = child.stdout.take().ok_or(CLOSED)?;
    let session = Arc::new(Session {
        external: crate::external_resume::Guards::default(),
        info: info.clone(),
        home: context.home,
        reasoning_effort: request.reasoning_effort,
        profile_id: request.profile_id,
        inner: Mutex::new(chat),
        #[cfg(windows)]
        job: Mutex::new(job),
        #[cfg(not(windows))]
        killer: Mutex::new(portable_pty::ChildKiller::clone_killer(&child)),
        exited: std::sync::atomic::AtomicBool::new(false),
    });
    let id = info.id.clone();
    {
        let mut chats = state.chats.lock().map_err(|_| CLOSED)?;
        let mut rows = state.remote_sessions.lock().map_err(|_| CLOSED)?;
        let mut metadata = json!(info);
        metadata["running"] = json!(true);
        rows.insert(id.clone(), metadata);
        chats.insert(id.clone(), session.clone());
    }
    // Pipe writes must never block the UI, the state mutex or the reader.
    let writer = Arc::downgrade(&session);
    thread::spawn(move || {
        for packet in rx {
            if writeln!(input, "{packet}").is_err() {
                if let Some(owner) = writer.upgrade() {
                    if let Ok(mut chat) = owner.inner.lock() {
                        chat.fail(CLOSED);
                    }
                }
                break;
            }
        }
    });
    let reader = session.clone();
    thread::spawn(move || {
        let _ = read_events(output, &reader);
        if let Ok(mut chat) = reader.inner.lock() {
            if !chat.closed {
                chat.fail(CLOSED);
            }
        }
        // The process monitor notices closure and terminates the entire job.
    });
    thread::spawn(move || {
        let status = loop {
            match child.try_wait() {
                Ok(Some(status)) => break Some(status),
                Err(_) => {
                    let _ = session.stop();
                    break child.wait().ok();
                }
                Ok(None) => {}
            }
            let stopping = session
                .inner
                .lock()
                .map(|mut chat| {
                    if chat
                        .deadline
                        .is_some_and(|deadline| deadline <= Instant::now())
                    {
                        chat.fail("等待 Codex 确认超时，已结束连接。");
                    }
                    chat.closed
                })
                .unwrap_or(true);
            if stopping {
                let _ = session.stop();
                break child.wait().ok();
            }
            thread::sleep(Duration::from_millis(200));
        };
        #[cfg(windows)]
        if session.stop().is_err() {
            let _ = app.emit(
                "terminal-stop-error",
                crate::StopError {
                    session_id: id,
                    error: "图形对话子进程仍在退出，请重试关闭。".into(),
                },
            );
            return;
        }
        if let Ok(mut chat) = session.inner.lock() {
            if !chat.closed {
                chat.fail(CLOSED);
            }
        }
        session
            .exited
            .store(true, std::sync::atomic::Ordering::Release);
        if let Some(state) = app.try_state::<AppState>() {
            if let Ok(mut rows) = state.remote_sessions.lock() {
                rows.remove(&id);
            }
        }
        let _ = app.emit(
            "terminal-exit",
            ExitNotice {
                session_id: id,
                exit_code: status.and_then(|s| s.code()).map(|c| c as u32),
            },
        );
    });
    Ok(info)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc::Receiver;

    fn opened() -> (Chat, Receiver<Value>) {
        let (tx, rx) = sync_channel(32);
        let mut chat = Chat::new(
            tx,
            AgentPermission::Restricted,
            Path::new("project"),
            "test",
        );
        chat.call("initialize", json!({})).unwrap();
        let init = rx.recv().unwrap();
        chat.receive(json!({"id":init["id"],"result":{}})).unwrap();
        assert_eq!(rx.recv().unwrap()["method"], "initialized");
        let start = rx.recv().unwrap();
        assert_eq!(start["params"]["sandbox"], "workspace-write");
        assert_eq!(start["params"]["approvalPolicy"], "on-request");
        chat.receive(
            json!({"id":start["id"],"result":{"thread":{"id":"thread"},"model":"test",
            "approvalPolicy":"on-request","approvalsReviewer":"user",
            "sandbox":{"type":"workspaceWrite","networkAccess":false}}}),
        )
        .unwrap();
        assert_eq!(chat.phase, "idle");
        (chat, rx)
    }
    fn send() -> Value {
        json!({"action":"send","input_id":Uuid::new_v4().to_string(),"text":"你好\n继续"})
    }
    #[test]
    fn handoff_requires_the_current_finished_turn_no_approval_and_local_control() {
        let (mut chat, rx) = opened();
        let eligible = |chat: &Chat| chat.can_handoff("thread", &chat.revision.to_string());
        assert!(!eligible(&chat));
        chat.action(&send(), None).unwrap();
        let turn = rx.recv().unwrap();
        chat.receive(json!({"id":turn["id"],"result":{"turn":{"id":"one"}}}))
            .unwrap();
        chat.receive(
            json!({"method":"item/commandExecution/requestApproval","id":88,
            "params":{"threadId":"thread","turnId":"one","command":"pwd"}}),
        )
        .unwrap();
        assert!(!eligible(&chat));
        let approval = chat.snapshot("tab", None)["approval"]["id"].clone();
        chat.action(
            &json!({"action":"decision", "request_id":approval, "allow":false}),
            None,
        )
        .unwrap();
        assert_eq!(rx.recv().unwrap()["result"]["decision"], "decline");
        assert!(!eligible(&chat));
        chat.receive(
            json!({"method":"turn/completed","params":{"threadId":"thread",
            "turn":{"id":"one","status":"completed"}}}),
        )
        .unwrap();
        assert!(eligible(&chat));
        assert_eq!(chat.finished_turn, "one");
        let old_revision = chat.revision.to_string();
        assert!(!chat.can_handoff("other", &old_revision));
        chat.action(&json!({"action":"claim"}), Some("phone"))
            .unwrap();
        assert!(!eligible(&chat));
        chat.action(&json!({"action":"release"}), None).unwrap();
        assert!(!chat.can_handoff("thread", &old_revision));
        assert!(eligible(&chat));
        chat.action(&send(), None).unwrap();
        let turn = rx.recv().unwrap();
        chat.receive(json!({"id":turn["id"], "error":{}})).unwrap();
        assert!(!eligible(&chat));
    }
    #[test]
    fn streaming_early_events_are_bound_to_the_turn_and_deduplicated() {
        let (mut chat, rx) = opened();
        let request = send();
        chat.action(&request, None).unwrap();
        chat.action(&request, None).unwrap();
        assert!(chat.action(&send(), None).is_err());
        let turn = rx.recv().unwrap();
        assert_eq!(turn["params"]["input"][0]["text"], "你好\n继续");
        assert!(rx.try_recv().is_err());
        for (id, delta) in [("other", "错"), ("t", "好")] {
            chat.receive(json!({"method":"item/agentMessage/delta","params":{"itemId":"m","threadId":"thread","turnId":id,"delta":delta}})).unwrap();
        }
        chat.receive(json!({"id":turn["id"],"result":{"turn":{"id":"t"}}}))
            .unwrap();
        assert_eq!(chat.snapshot("id", None)["messages"][1]["text"], "好");
        chat.receive(json!({"method":"item/completed","params":{"threadId":"thread","turnId":"t","item":{"id":"m","type":"agentMessage","text":"好的"}}})).unwrap();
        chat.receive(json!({"method":"turn/diff/updated","params":{"threadId":"thread","turnId":"t","diff":"+修改"}})).unwrap();
        chat.receive(json!({"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"t","status":"completed"}}})).unwrap();
        assert_eq!(chat.messages.len(), 2);
        assert_eq!(chat.messages[1].text, "好的");
        assert_eq!(chat.diff, "+修改");
        chat.action(&send(), None).unwrap();
        assert_eq!(chat.diff, "");
        assert_eq!(rx.recv().unwrap()["params"]["threadId"], "thread");
    }

    #[test]
    fn queued_desktop_send_cannot_take_back_a_new_mobile_lease() {
        let (mut chat, rx) = opened();
        chat.action(&json!({"action":"claim"}), Some("phone")).unwrap();
        let mut item = send();
        item["queued"] = json!(true);
        assert!(chat.action(&item, None).is_err());
        assert!(chat.lease.controls_input("phone"));
        assert!(rx.try_recv().is_err());
    }

    #[test]
    fn remote_control_is_exclusive_and_local_stop_releases_it() {
        let (mut chat, rx) = opened();
        let phone = Some("phone");
        let tablet = Some("tablet");
        assert!(chat.action(&send(), phone).is_err());
        chat.action(&json!({"action":"claim"}), phone).unwrap();
        chat.action(&send(), phone).unwrap();
        let turn = rx.recv().unwrap();
        chat.receive(json!({"id":turn["id"],"result":{"turn":{"id":"t"}}}))
            .unwrap();
        for (id, turn_id) in [(10, "old"), (11, "t"), (12, "t")] {
            chat.receive(
                json!({"method":"item/commandExecution/requestApproval","id":id,
                "params":{"threadId":"thread","turnId":turn_id,"command":"pwd"}}),
            )
            .unwrap();
        }
        assert_eq!(
            rx.recv().unwrap(),
            json!({"id":10,"result":{"decision":"decline"}})
        );
        let state = chat.snapshot("tab", phone);
        assert_eq!(state["can_write"], true);
        assert_eq!(chat.snapshot("tab", Some(""))["can_write"], false);
        assert_eq!(state["phase"], "approval");
        let approve =
            json!({"action":"decision","allow":true,"request_id":state["approval"]["id"]});
        chat.action(&json!({"action":"claim"}), tablet).unwrap();
        assert!(chat.action(&approve, phone).is_err());
        chat.action(&approve, tablet).unwrap();
        assert!(chat.action(&approve, tablet).is_err());
        assert_eq!(
            rx.recv().unwrap(),
            json!({"id":11,"result":{"decision":"accept"}})
        );
        assert!(
            chat.action(&json!({"action":"stop","turn_id":"wrong"}), None)
                .is_err()
        );
        chat.action(&json!({"action":"stop","turn_id":"t"}), None)
            .unwrap();
        assert_eq!(rx.recv().unwrap()["method"], "turn/interrupt");
        assert_eq!(
            rx.recv().unwrap(),
            json!({"id":12,"result":{"decision":"decline"}})
        );
        assert_eq!(chat.snapshot("tab", tablet)["can_write"], false);
        chat.receive(json!({"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"t","status":"interrupted"}}})).unwrap();
        assert_eq!(chat.phase, "interrupted");
    }

    #[test]
    fn reject_bad_requests_and_hide_errors_and_credentials() {
        let (mut chat, rx) = opened();
        let mut request = send();
        request["text"] = json!("中".repeat(6000));
        assert!(chat.action(&request, None).is_err());
        assert!(chat.action(&json!({"action":"turn/start"}), None).is_err());
        chat.action(&send(), None).unwrap();
        let turn = rx.recv().unwrap();
        chat.receive(json!({"id":turn["id"],"error":{"message":"private-value"}}))
            .unwrap();
        assert!(
            !chat
                .snapshot("tab", None)
                .to_string()
                .contains("private-value")
        );
        let context = official::Context {
            home: "home".into(),
            cli: "User's CLI/codex.cmd".into(),
            env: vec![],
        };
        let cmd = command(
            &context,
            Path::new("prøject"),
            Some("private-value"),
            vec![],
            "",
        )
        .unwrap();
        assert!(
            cmd.get_args()
                .all(|a| !a.to_string_lossy().contains("private-value"))
        );
        assert!(cmd.get_envs().all(|(k, _)| k != "OPENAI_API_KEY"));
    }

    #[test]
    fn rejects_unexpected_policy_and_maintains_bounded_unicode_messages() {
        let (mut chat, _) = opened();
        for n in 0..100 {
            chat.message("assistant", &n.to_string(), &"诗".repeat(10000), true);
        }
        assert!(chat.messages.len() <= 64);
        assert!(chat.messages.iter().map(|m| m.text.len()).sum::<usize>() <= 160000);
        chat.pending.insert(5, "thread/start");
        chat.receive(json!({"id":5,"result":{"thread":{"id":"invalid"},"sandbox":{"type":"dangerFullAccess"},"approvalPolicy":"never"}})).unwrap();
        assert!(chat.closed);
        assert!(chat.action(&send(), None).is_err());
    }
}
