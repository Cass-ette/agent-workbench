use crate::{AgentPermission, AppState, StartTerminalRequest};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde_json::{Value, json};
use std::{
    collections::VecDeque,
    fs,
    io::{Read, Write},
    net::{TcpListener, TcpStream},
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::{Duration, Instant},
};
use tauri::{Emitter, Manager};

struct Upload {
    owner: String,
    session: String,
    path: PathBuf,
    total: u64,
    received: u64,
}
#[derive(Default)]
pub struct Uploads {
    files: std::collections::HashMap<String, Upload>,
}
impl Uploads {
    fn receive(
        &mut self,
        root: PathBuf,
        request: &Value,
        session: &str,
        owner: &str,
    ) -> Result<Value, String> {
        let id = request["upload_id"].as_str().ok_or("附件标识无效")?;
        uuid::Uuid::parse_str(id).map_err(|_| "附件标识无效")?;
        let total = request["size"]
            .as_u64()
            .filter(|n| *n > 0 && *n <= 20 * 1024 * 1024)
            .ok_or("附件超过 20 MB")?;
        let offset = request["offset"].as_u64().ok_or("附件偏移无效")?;
        let data = STANDARD
            .decode(request["data"].as_str().ok_or("附件数据无效")?)
            .map_err(|_| "附件数据无效")?;
        if data.is_empty() || data.len() > 131_072 {
            return Err("附件分段过大".into());
        }
        if !self.files.contains_key(id) {
            if offset != 0 || self.files.values().filter(|f| f.received < f.total).count() >= 4 {
                return Err("请重新选择附件或等待当前传输完成".into());
            }
            fs::create_dir_all(&root).map_err(|e| e.to_string())?;
            let name: String = request["name"]
                .as_str()
                .unwrap_or("attachment")
                .chars()
                .map(|c| {
                    if c.is_alphanumeric() || ".-_".contains(c) {
                        c
                    } else {
                        '_'
                    }
                })
                .take(80)
                .collect();
            let path = root.join(format!("{id}-{name}"));
            fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&path)
                .map_err(|_| "电脑无法保存附件")?;
            self.files.insert(
                id.into(),
                Upload {
                    owner: owner.into(),
                    session: session.into(),
                    path,
                    total,
                    received: 0,
                },
            );
        }
        let upload = self.files.get_mut(id).ok_or("附件不存在")?;
        if upload.owner != owner
            || upload.session != session
            || upload.total != total
            || upload.received != offset
            || offset + data.len() as u64 > total
        {
            return Err("附件传输顺序不一致，请重新选择".into());
        }
        fs::OpenOptions::new()
            .append(true)
            .open(&upload.path)
            .map_err(|e| e.to_string())?
            .write_all(&data)
            .map_err(|e| e.to_string())?;
        upload.received += data.len() as u64;
        Ok(json!({"received":upload.received,"complete":upload.received==total}))
    }
    fn path(&self, id: &str, session: &str, owner: &str) -> Result<String, String> {
        let upload = self
            .files
            .get(id)
            .filter(|u| u.owner == owner && u.session == session && u.received == u.total)
            .ok_or("附件尚未传输完成")?;
        Ok(upload.path.to_string_lossy().into_owned())
    }
    fn resolve(&self, request: &Value, session: &str, owner: &str) -> Result<Vec<String>, String> {
        if request.get("attachments").is_some() {
            return Err("远程附件须先上传到当前会话。".into());
        }
        let Some(ids) = request.get("attachment_ids") else { return Ok(vec![]); };
        let ids = ids.as_array().filter(|ids| ids.len() <= crate::chat_attachments::LIMIT)
            .ok_or("附件列表无效，最多 8 个附件。")?;
        ids.iter().map(|id| self.path(id.as_str().ok_or("附件标识无效")?, session, owner)).collect()
    }
    fn cancel(&mut self, id: &str, session: &str, owner: &str) {
        if self
            .files
            .get(id)
            .is_some_and(|u| u.session == session && u.owner == owner)
        {
            if let Some(upload) = self.files.remove(id) {
                if upload.received < upload.total {
                    let _ = fs::remove_file(upload.path);
                }
            }
        }
    }
}

#[derive(Default)]
pub struct Replay {
    bytes: VecDeque<u8>,
    pub(super) last_activity: f64,
    base: u64,
    owner: String,
    expires: Option<Instant>,
    release_reason: &'static str,
    seen: VecDeque<String>,
    pub exit_code: Option<u32>,
    reader_done: bool,
    pending_exit: Option<u32>,
}
impl Replay {
    pub fn opened() -> Self {
        let mut replay = Self::default();
        replay.note_activity();
        replay
    }
    pub fn note_activity(&mut self) {
        self.last_activity = chrono::Utc::now().timestamp_millis() as f64 / 1000.0;
    }
    pub fn process_exited(&mut self, code: u32) {
        self.note_activity();
        self.pending_exit = Some(code);
        if self.reader_done {
            self.exit_code = Some(code);
        }
    }
    pub fn output_finished(&mut self) {
        self.reader_done = true;
        self.exit_code = self.pending_exit;
    }
    pub fn has_remote_control(&self) -> bool {
        !self.owner.is_empty() && self.expires.is_some_and(|t| t > Instant::now())
    }
    pub(super) fn controls_input(&self, client: &str) -> bool {
        self.owner == client && self.has_remote_control()
    }
    pub fn append(&mut self, bytes: &[u8]) {
        if !bytes.is_empty() { self.note_activity(); }
        self.bytes.extend(bytes);
        while self.bytes.len() > 1_048_576 {
            self.bytes.pop_front();
            self.base += 1;
        }
    }
    pub fn release(&mut self) {
        self.expires = None;
        self.release_reason = "desktop";
    }
    pub(super) fn detach(&mut self, client: &str) {
        if self.owner == client {
            self.expires = None;
            self.release_reason = "read_only";
        }
    }
    pub(super) fn claim(&mut self, client: &str) {
        self.owner = client.into();
        self.expires = Some(Instant::now() + Duration::from_secs(30));
        self.release_reason = "";
    }
    fn open_session(&mut self, op: &str, client: &str, session: &Value) -> Result<Value, String> {
        if session["running"] != true {
            return Err("电脑会话已结束或不存在，请刷新".into());
        }
        if op == "attach" {
            self.claim(client);
        }
        Ok(session.clone())
    }
    pub(super) fn require_control(&mut self, client: &str, input: Option<&str>) -> Result<bool, String> {
        if client.is_empty()
            || self.owner != client
            || self.expires.is_none_or(|t| t <= Instant::now())
        {
            return Err("当前为只读查看；请重新点接续并控制".into());
        }
        self.expires = Some(Instant::now() + Duration::from_secs(30));
        if let Some(id) = input {
            if id.is_empty() || id.len() > 80 {
                return Err("输入标识无效".into());
            }
            if self.seen.iter().any(|s| s == id) {
                return Ok(false);
            }
            self.seen.push_back(id.into());
            if self.seen.len() > 256 {
                self.seen.pop_front();
            }
        }
        Ok(true)
    }
    fn poll_output(&mut self, request: &Value, client: &str) -> Value {
        // A viewer can share a connection with a controller. Never renew its lease.
        let viewer = if request["read_only"] == true { "" } else { client };
        self.snapshot(request["after"].as_u64().unwrap_or(0), viewer)
    }
    pub(super) fn snapshot(&mut self, after: u64, client: &str) -> Value {
        let control = !client.is_empty()
            && self.owner == client
            && self.expires.is_some_and(|t| t > Instant::now());
        let state = if control {
            self.expires = Some(Instant::now() + Duration::from_secs(30));
            "controlled"
        } else if !client.is_empty() && self.owner == client {
            if self.release_reason.is_empty() { "expired" } else { self.release_reason }
        } else if self.has_remote_control() { "other_device" } else { "read_only" };
        let start = after
            .max(self.base)
            .min(self.base + self.bytes.len() as u64);
        let bytes: Vec<u8> = self
            .bytes
            .iter()
            .skip((start - self.base) as usize)
            .take(65_536)
            .copied()
            .collect();
        json!({"data":STANDARD.encode(&bytes),"after":start+bytes.len() as u64,"truncated":after<self.base,"can_write":control,"control_state":state,"exit_code":self.exit_code})
    }
}

#[derive(Default)]
pub struct Service {
    current: Mutex<Option<(Arc<AtomicBool>, PathBuf, String)>>,
    discovery: crate::discovery::Publisher,
}
impl Service {
    pub fn set(&self, app: tauri::AppHandle, enabled: bool) -> Result<(), String> {
        let mut current = self.current.lock().map_err(|_| "接续服务状态不可用")?;
        if let Some((running, path, _)) = current.take() {
            running.store(false, Ordering::SeqCst);
            let _ = fs::remove_file(path);
        }
        if !enabled {
            for session in app.state::<AppState>().chats.lock().map_err(|_| "对话不可用")?.values() {
                session.release();
            }
            self.discovery.set(false, 22)?;
            return Ok(());
        }
        let listener = TcpListener::bind("127.0.0.1:0").map_err(|e| e.to_string())?;
        listener.set_nonblocking(true).map_err(|e| e.to_string())?;
        let port = listener.local_addr().map_err(|e| e.to_string())?.port();
        let token = format!("{}{}", uuid::Uuid::new_v4(), uuid::Uuid::new_v4());
        let path = PathBuf::from(std::env::var_os("USERPROFILE").ok_or("找不到当前电脑账号")?)
            .join(".agent-workbench/remote.json");
        fs::create_dir_all(path.parent().unwrap()).map_err(|e| e.to_string())?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(path.parent().unwrap(), fs::Permissions::from_mode(0o700))
                .map_err(|e| e.to_string())?;
        }
        fs::write(
            &path,
            json!({"schema":1,"port":port,"token":token}).to_string(),
        )
        .map_err(|e| e.to_string())?;
        let running = Arc::new(AtomicBool::new(true));
        *current = Some((running.clone(), path, token.clone()));
        let ssh_port = app.state::<AppState>().config.lock().map(|c| c.remote_ssh_port).unwrap_or(22);
        let _ = self.discovery.set(true, if ssh_port == 0 { 22 } else { ssh_port });
        thread::spawn(move || {
            while running.load(Ordering::SeqCst) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        let app = app.clone();
                        let token = token.clone();
                        let running = running.clone();
                        thread::spawn(move || serve(stream, &token, app, running));
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(100))
                    }
                    Err(_) => break,
                }
            }
        });
        Ok(())
    }
}

#[tauri::command]
pub fn set_remote_discovery_port(state: tauri::State<'_, AppState>, port: u16) -> Result<(), String> {
    if port == 0 { return Err("SSH 端口无效".into()); }
    let enabled = state.config.lock().map_err(|_| "配置不可用")?.remote_enabled;
    state.remote.discovery.set(enabled, port)?;
    let mut config = state.config.lock().map_err(|_| "配置不可用")?;
    config.remote_ssh_port = port;
    crate::write_config(&state.config_path, &config)
}

fn read_request(stream: &mut TcpStream, token: &str) -> Result<Value, String> {
    stream
        .set_read_timeout(Some(Duration::from_secs(10)))
        .map_err(|e| e.to_string())?;
    stream
        .set_write_timeout(Some(Duration::from_secs(10)))
        .map_err(|e| e.to_string())?;
    let mut bytes = Vec::new();
    let mut buffer = [0; 8192];
    let header_end = loop {
        let count = stream.read(&mut buffer).map_err(|_| "请求未完成")?;
        if count == 0 {
            return Err("请求未完成".into());
        }
        bytes.extend_from_slice(&buffer[..count]);
        if let Some(index) = bytes.windows(4).position(|s| s == b"\r\n\r\n") {
            break index + 4;
        }
        if bytes.len() > 8192 {
            return Err("请求头过大".into());
        }
    };
    let header = std::str::from_utf8(&bytes[..header_end]).map_err(|_| "请求头无效")?;
    let mut lines = header.split("\r\n");
    if lines.next() != Some("POST /rpc HTTP/1.1") {
        return Err("请求无效".into());
    }
    let mut headers = std::collections::HashMap::new();
    for line in lines.filter(|s| !s.is_empty()) {
        let (key, value) = line.split_once(':').ok_or("请求头无效")?;
        if headers
            .insert(key.to_ascii_lowercase(), value.trim().to_owned())
            .is_some()
        {
            return Err("重复请求头".into());
        }
    }
    if headers.get("authorization").map(String::as_str) != Some(format!("Bearer {token}").as_str())
        || headers.contains_key("transfer-encoding")
    {
        return Err("未授权".into());
    }
    let length: usize = headers
        .get("content-length")
        .ok_or("请求缺少长度")?
        .parse()
        .map_err(|_| "请求长度无效")?;
    if length == 0 || length > 1_048_576 {
        return Err("请求过大".into());
    }
    while bytes.len() < header_end + length {
        let count = stream.read(&mut buffer).map_err(|_| "请求未完成")?;
        if count == 0 {
            return Err("请求未完成".into());
        }
        bytes.extend_from_slice(&buffer[..count]);
    }
    serde_json::from_slice(&bytes[header_end..header_end + length])
        .map_err(|_| "请求格式无效".into())
}
fn serve(mut stream: TcpStream, token: &str, app: tauri::AppHandle, running: Arc<AtomicBool>) {
    let result = read_request(&mut stream, token).and_then(|request| {
        if !running.load(Ordering::SeqCst) {
            return Err("电脑已关闭接续服务".into());
        }
        // Only authenticated desktop RPC, never a browser routed by the relay.
        if request["op"] == "phone-auth" {
            uuid::Uuid::parse_str(request["client_id"].as_str().unwrap_or("")).map_err(|_| "控制端标识无效")?;
            return app.state::<crate::relay::Relay>().phone_request(&request);
        }
        let state_request = request["op"] == "state";
        let mut value = operation(&app, request)?;
        if state_request {
            if let Some(phone) = app.state::<crate::relay::Relay>().phone_status() {
                value["phone_auth"] = phone;
            }
        }
        Ok(value)
    });
    let body = match result {
        Ok(value) => json!({"ok":true,"value":value}),
        Err(error) => json!({"ok":false,"error":error}),
    }
    .to_string();
    let _ = write!(
        stream,
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{}",
        body.len(),
        body
    );
}

// Drop the registry locks before inspecting individual terminals. A remote
// attach already holds the replay lock when it checks the session metadata.
fn session_rows(state: &AppState) -> Result<Vec<Value>, String> {
    let mut rows: Vec<_> = state.remote_sessions.lock().map_err(|_| "会话不可用")?
        .values().cloned().collect();
    let outputs = state.remote_output.lock().map_err(|_| "终端输出不可用")?.clone();
    let terminals = state.terminals.lock().map_err(|_| "终端会话不可用")?.clone();
    let chats = state.chats.lock().map_err(|_| "对话不可用")?.clone();
    for row in &mut rows {
        if let Some(chat) = row["id"].as_str().and_then(|id| chats.get(id)) {
            chat.annotate(row);
            continue;
        }
        row["phase"] = json!("unknown");
        if let Some(output) = row["id"].as_str().and_then(|id| outputs.get(id)) {
            if let Ok(replay) = output.try_lock() {
                row["last_activity"] = json!(replay.last_activity);
                row["remote_control"] = json!(row["running"] == true && replay.has_remote_control());
            }
        }
        if let Some(terminal) = row["id"].as_str().and_then(|id| terminals.get(id)) {
            terminal.conversation.annotate(row);
        }
    }
    Ok(rows)
}

#[tauri::command]
pub fn terminal_activity(state: tauri::State<'_, AppState>) -> Result<Vec<Value>, String> {
    // Only the local webview needs native IDs. Keep them out of the phone's state.
    let mut rows = session_rows(&state)?;
    let terminals = state.terminals.lock().map_err(|_| "终端会话不可用")?.clone();
    let chats = state.chats.lock().map_err(|_| "对话不可用")?.clone();
    for row in &mut rows {
        let Some(id) = row["id"].as_str() else { continue };
        let thread = if let Some(chat) = chats.get(id) {
            chat.external_target().ok().map(|(thread, _, _)| thread)
        } else {
            terminals.get(id).and_then(|terminal| terminal.conversation.bookmark_thread())
        };
        if let Some(thread) = thread { row["thread_id"] = json!(thread); }
    }
    Ok(rows)
}

fn is_running_history(row: &Value, reference: &str) -> bool {
    row["running"] == true && row["history_ref"].as_str() == Some(reference)
}

fn official_launch(request: &Value) -> Result<bool, String> {
    let official = request["scope"] == "official";
    if !official {
        if request["profile_id"] == crate::official::PROFILE && request["history_action"] != "original" {
            return Err("请从官方账号入口启动 Codex".into());
        }
        return Ok(false);
    }
    if request["client"] != "codex" || request.get("reasoning_effort").is_some()
        || request.get("history_action").is_some_and(|v| v != "" && v != "recent")
        || ["history_ref", "profile_id", "model"].iter().any(|key| {
            request.get(*key).is_some_and(|value| value != "")
        }) {
        return Err("官方账号仅支持新建或恢复原 Codex 对话。".into());
    }
    Ok(true)
}

pub(super) fn operation(app: &tauri::AppHandle, request: Value) -> Result<Value, String> {
    let text = |key: &str| request.get(key).and_then(Value::as_str).unwrap_or("");
    let op = text("op");
    if op == "ping" {
        return Ok(json!({"schema":1}));
    }
    let client_id = text("client_id");
    uuid::Uuid::parse_str(client_id).map_err(|_| "控制端标识无效")?;
    let state = app.state::<AppState>();
    if op == "state" {
        let config = state.config.lock().map_err(|_| "配置不可用")?.clone();
        let sessions = session_rows(&state)?;
        return Ok(
            json!({"schema":1,"platform":"windows","clients":["claude","codex","agy"],"capabilities":["sessions","observe","conversation","conversation-send","conversation-file-v1","chat-v1","chat-attachments-v1","launch","system-cli","official-codex","history","history-archive","history-projects","history-project-archive","reasoning-effort","models","attachments"],
            "profiles":config.profiles,"workspace":config.workspace,"workspaces":[],"profile_id":config.selected_profile_id,
            "client":config.client,"model":config.model,"agy_protocols":config.agy_protocols,"permissions":config.remote_permissions,"sessions":sessions}),
        );
    }
    let root = app.path().app_config_dir().map_err(|e| e.to_string())?;
    if op == "history" {
        let rows = if text("workspace").is_empty() {
            crate::history::scan_all(&root)
        } else {
            crate::history::scan_project(&root, &PathBuf::from(text("workspace")))
        };
        let rows: Vec<_> = rows
            .into_iter()
            .filter(|r| text("client").is_empty() || r.client == text("client"))
            .filter(|r| request["include_archived"] == true || !r.archived)
            .collect();
        return Ok(json!({"sessions":rows}));
    }
    if op == "history-archive" {
        let archived = request["archived"].as_bool().ok_or("归档状态无效")?;
        crate::history::set_archived(&root, text("history_ref"), text("history_id"), text("client"), archived)?;
        return Ok(json!({"archived":archived}));
    }
    if op == "history-projects" {
        let mut projects = crate::history::list_projects(&root);
        if request["include_archived"].as_bool() != Some(true) {
            projects.retain(|p| !p.archived);
        }
        return Ok(json!({"projects": projects}));
    }
    if op == "history-project-archive" {
        let archived = request["archived"].as_bool().ok_or("项目归档状态无效")?;
        crate::history::archive_project(&root, text("project_id"), archived)?;
        return Ok(json!({"archived": archived}));
    }
    if op == "history-rename" {
        crate::history::rename_session(&root, text("history_ref"), text("title"))?;
        return Ok(json!({"renamed":true}));
    }
    if op == "history-project-create" {
        let parent_id = request.get("parent_id").and_then(Value::as_str).filter(|value| !value.is_empty()).map(str::to_owned);
        let project = crate::history::create_project(&root, text("name"), parent_id)?;
        return Ok(json!({"project":project}));
    }
    if op == "history-project-rename" {
        crate::history::rename_project(&root, text("project_id"), text("name"))?;
        return Ok(json!({"renamed":true}));
    }
    if op == "history-project-delete" {
        crate::history::delete_project(&root, text("project_id"))?;
        return Ok(json!({"deleted":true}));
    }
    if op == "history-project-assign" {
        let project_id = request.get("project_id").and_then(Value::as_str).filter(|value| !value.is_empty()).map(str::to_owned);
        crate::history::assign_session_project(&root, text("history_ref"), project_id)?;
        return Ok(json!({"assigned":true}));
    }
    if op == "models" {
        let models = tauri::async_runtime::block_on(crate::models_for_profile(
            text("profile_id").into(),
            state,
        ))?;
        return Ok(json!(models));
    }
    if op == "launch" {
        let client = text("client").to_string();
        let workspace = text("workspace").to_string();
        let official = official_launch(&request)?;
        let chat = request.get("chat").map(|v| v.as_bool().ok_or("无效的对话模式")).transpose()?.unwrap_or(false);
        if chat && (client != "codex" || !matches!(text("scope"), "workbench" | "official")
            || !text("history_action").is_empty() || !text("history_id").is_empty() || !text("history_ref").is_empty()
            || !matches!(text("session_mode"), "" | "new")) {
            return Err("图形对话仅支持在工作台新建 Codex 会话。".into());
        }
        let started = if text("scope") == "system" && text("history_action").is_empty() {
            crate::start_global_terminal(client, workspace, app.clone(), state)?
        } else {
            let action = text("history_action");
            let rows = if action.is_empty() {
                vec![]
            } else {
                crate::history::scan_project(&root, &PathBuf::from(&workspace))
            };
            let source = rows.into_iter().find(|r| {
                r.client == client && (!official || r.scope == "official") &&
                    (if action == "recent" { !r.archived } else { r.history_ref == text("history_ref") })
            });
            if !action.is_empty() && source.is_none() {
                return Err(if official { "电脑当前项目暂无 Codex 官方账号对话可恢复。" } else { "电脑当前项目找不到这条会话" }.into());
            }
            if let Some(row) = &source {
                if matches!(action, "recent" | "original") {
                    if let Some(info) = crate::chat::running(&state, row)? {
                        return serde_json::to_value(info).map_err(|_| "对话不可用".into());
                    }
                    let existing = state
                        .remote_sessions
                        .lock()
                        .map_err(|_| "会话不可用")?
                        .values()
                        .find(|r| is_running_history(r, &row.history_ref))
                        .cloned();
                    if let Some(existing) = existing {
                        return Ok(existing);
                    }
                    if state
                        .remote_sessions
                        .lock()
                        .map_err(|_| "会话不可用")?
                        .values()
                        .any(|r| {
                            r["running"] == true
                                && r["workspace"].as_str() == Some(workspace.as_str())
                                && r["client"].as_str() == Some(client.as_str())
                                && r["chat"] != true && r.get("history_ref").is_none()
                        })
                    {
                        return Err("此项目有正在运行的会话，请从电脑运行列表接续；要恢复其他历史，请先确认原会话已结束".into());
                    }
                }
            }
            let permission = state
                .config
                .lock()
                .map_err(|_| "配置不可用")?
                .remote_permissions
                .get(&client)
                .cloned()
                .ok_or("请先在电脑确认 Agent 权限设置")?;
            let permission_mode = serde_json::from_value::<AgentPermission>(json!(permission))
                .map_err(|_| "权限无效")?;
            let profile_id = if official { crate::official::PROFILE } else { text("profile_id") }.to_string();
            let agy_protocol = if client == "agy" {
                let config = state.config.lock().map_err(|_| "配置不可用")?;
                config.agy_protocols.get(&profile_id).cloned()
            } else { None };
            let gateway = state
                .config
                .lock()
                .map_err(|_| "配置不可用")?
                .profiles
                .iter()
                .find(|p| p.id == profile_id)
                .map(|p| p.gateway.clone());
            crate::start_terminal(
                StartTerminalRequest {
                    chat,
                    profile_id,
                    client,
                    model: text("model").into(),
                    workspace,
                    session_mode: if source.is_some() { "resume" } else { "new" }.into(),
                    history_ref: source.as_ref().map(|r| r.history_ref.clone()),
                    history_id: source.as_ref().map(|r| r.id.clone()),
                    confirmed_gateway: gateway,
                    history_action: if source.is_some() {
                        Some(if action == "fork" { "fork" } else { "original" }.into())
                    } else {
                        None
                    },
                    permission_mode,
                    agy_protocol,
                    reasoning_effort: request.get("reasoning_effort").map(|value| value.as_str().map(str::to_owned).ok_or("思考强度无效")).transpose()?,
                },
                app.clone(),
                state,
            )?
        };
        let _ = app.emit("remote-terminal-created", &started);
        return Ok(serde_json::to_value(started.info).map_err(|e| e.to_string())?);
    }
    let id = text("session_id");
    if !state.remote_sessions.lock().map_err(|_| "会话不可用")?.contains_key(id) {
        return Err("该会话不可远程接续。".into());
    }
    if op == "conversation-file" {
        return crate::conversation_file::preview(&state, id, text("path"));
    }
    if op == "chat" {
        let mut body = request.clone();
        if text("action") == "send" {
            let paths = state.remote_uploads.lock().map_err(|_| "附件状态不可用")?
                .resolve(&request, id, client_id)?;
            body["attachments"] = json!(paths);
        }
        return crate::chat::action(&state, id, &body, Some(client_id));
    }
    if matches!(op, "attachment" | "attachment-cancel") {
        let chat = state.chats.lock().map_err(|_| "会话不可用")?.get(id).cloned();
        if let Some(chat) = chat {
            if op == "attachment" {
                chat.require_upload_control(client_id)?;
                return state.remote_uploads.lock().map_err(|_| "附件状态不可用")?
                    .receive(root.join("attachments/remote"), &request, id, client_id);
            }
            state.remote_uploads.lock().map_err(|_| "附件状态不可用")?
                .cancel(text("upload_id"), id, client_id);
            return Ok(json!({"ok":true}));
        }
    }
    if op == "output" {
        let output = state
            .remote_output
            .lock()
            .map_err(|_| "终端输出不可用")?
            .get(id)
            .cloned()
            .ok_or("会话已不存在")?;
        let value = output
            .lock()
            .map_err(|_| "终端输出不可用")?
            .poll_output(&request, client_id);
        return Ok(value);
    }
    let handle = state
        .terminals
        .lock()
        .map_err(|_| "会话不可用")?
        .get(id)
        .cloned()
        .ok_or("电脑会话已结束或不存在，请刷新")?;
    if matches!(op, "conversation" | "conversation-send") {
        let controls = request["read_only"] != true &&
            handle.replay.lock().map_err(|_| "终端控制状态不可用")?.controls_input(client_id);
        if op == "conversation" {
            return handle.conversation.remote(id, text("if_revision"), controls);
        }
        if !controls {
            return Err("请先接续并控制这条电脑会话。".into());
        }
        let paths = state.remote_uploads.lock().map_err(|_| "附件状态不可用")?
            .resolve(&request, id, client_id)?;
        return crate::terminal_queue::remote_send(handle, id, client_id, &request, paths);
    }
    let mut replay = handle.replay.lock().map_err(|_| "终端输出不可用")?;
    match op {
        "attachment" => {
            replay.require_control(client_id, None)?;
            state
                .remote_uploads
                .lock()
                .map_err(|_| "附件状态不可用")?
                .receive(root.join("attachments/remote"), &request, id, client_id)
        }
        "attachment-cancel" => {
            state
                .remote_uploads
                .lock()
                .map_err(|_| "附件状态不可用")?
                .cancel(text("upload_id"), id, client_id);
            Ok(json!({"ok":true}))
        }
        "attachment-paste" => {
            let path = state
                .remote_uploads
                .lock()
                .map_err(|_| "附件状态不可用")?
                .path(text("upload_id"), id, client_id)?;
            if replay.require_control(client_id, Some(text("upload_id")))? {
                let bytes = format!("\u{1b}[200~{} \u{1b}[201~", crate::quote_powershell(&path));
                handle
                    .writer
                    .lock()
                    .map_err(|_| "终端不可用")?
                    .as_mut()
                    .ok_or("终端已退出")?
                    .write_all(bytes.as_bytes())
                    .map_err(|e| e.to_string())?;
                replay.note_activity();
            }
            Ok(json!({"attached":true}))
        }
        "attach" | "observe" => {
            let sessions = state.remote_sessions.lock().map_err(|_| "会话不可用")?;
            replay.open_session(op, client_id, sessions.get(id).ok_or("会话不存在")?)
        }
        "detach" => {
            replay.detach(client_id);
            Ok(json!({"detached":true}))
        }
        "input" => {
            if !replay.require_control(client_id, Some(text("input_id")))? {
                return Ok(json!({"accepted":true}));
            }
            let bytes = STANDARD.decode(text("data")).map_err(|_| "输入格式无效")?;
            if bytes.len() > 65_536 {
                return Err("输入过大".into());
            }
            handle
                .writer
                .lock()
                .map_err(|_| "终端不可用")?
                .as_mut()
                .ok_or("终端已退出")?
                .write_all(&bytes)
                .map_err(|e| e.to_string())?;
            if !bytes.is_empty() { replay.note_activity(); }
            Ok(json!({"accepted":true}))
        }
        "resize" => {
            replay.require_control(client_id, None)?;
            drop(replay);
            handle
                .master
                .lock()
                .map_err(|_| "终端不可用")?
                .as_ref()
                .ok_or("终端已退出")?
                .resize(portable_pty::PtySize {
                    cols: request["cols"].as_u64().unwrap_or(80).clamp(10, 400) as u16,
                    rows: request["rows"].as_u64().unwrap_or(24).clamp(2, 200) as u16,
                    pixel_width: 0,
                    pixel_height: 0,
                })
                .map_err(|e| e.to_string())?;
            Ok(json!({"ok":true}))
        }
        "stop" => {
            replay.require_control(client_id, None)?;
            drop(replay);
            tauri::async_runtime::block_on(crate::stop_terminal(id.into(), state))?;
            Ok(json!({"stopping":true}))
        }
        _ => Err("电脑版本尚不支持此功能".into()),
    }
}

#[tauri::command]
pub fn sync_remote_permissions(
    state: tauri::State<'_, AppState>,
    permissions: std::collections::HashMap<String, String>,
) -> Result<(), String> {
    if permissions.iter().any(|(k, v)| {
        !matches!(k.as_str(), "codex" | "claude" | "agy")
            || !matches!(v.as_str(), "restricted" | "standard" | "full" | "dangerous")
    }) {
        return Err("权限设置无效".into());
    }
    let mut config = state.config.lock().map_err(|_| "配置不可用")?;
    config.remote_permissions = permissions;
    crate::write_config(&state.config_path, &config)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn official_launch_is_explicit_and_cannot_override_provider_or_fork() {
        let launch = json!({"client":"codex","scope":"official","workspace":"project"});
        assert_eq!(official_launch(&launch), Ok(true));
        let mut recent = launch.clone();
        recent["history_action"] = json!("recent");
        assert_eq!(official_launch(&recent), Ok(true));
        recent["profile_id"] = json!("other");
        assert!(official_launch(&recent).is_err());
        assert_eq!(official_launch(&json!({"client":"codex","scope":"system"})), Ok(false));
        for field in ["client","profile_id","model","history_action","history_ref","reasoning_effort"] {
            let mut invalid = launch.clone();
            invalid[field] = json!("other");
            assert!(official_launch(&invalid).is_err());
        }
        assert!(official_launch(&json!({"client":"codex","scope":"workbench","profile_id":crate::official::PROFILE})).is_err());
    }

    #[test]
    fn attachment_is_ordered_and_bound_to_session() {
        let root = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        let mut uploads = Uploads::default();
        let id = uuid::Uuid::new_v4().to_string();
        let mut request = json!({"upload_id":id,"name":"../../image.png","size":4,"offset":0,"data":STANDARD.encode([1,2])});
        assert_eq!(
            uploads
                .receive(root.clone(), &request, "session", "phone")
                .unwrap()["complete"],
            false
        );
        assert!(
            uploads
                .receive(root.clone(), &request, "other", "phone")
                .is_err()
        );
        let refs = json!({"attachment_ids":[id]});
        assert!(uploads.resolve(&refs, "session", "phone").is_err());
        request["offset"] = json!(2);
        request["data"] = json!(STANDARD.encode([3, 4]));
        assert_eq!(
            uploads
                .receive(root.clone(), &request, "session", "phone")
                .unwrap()["complete"],
            true
        );
        let path = PathBuf::from(uploads.path(&id, "session", "phone").unwrap());
        assert_eq!(path.parent().unwrap(), root);
        assert_eq!(uploads.resolve(&refs, "session", "phone").unwrap(), vec![path.to_string_lossy()]);
        assert!(uploads.resolve(&refs, "session", "other").is_err());
        assert!(uploads.resolve(&refs, "other", "phone").is_err());
        assert!(uploads.resolve(&json!({"attachments":["C:/invalid"]}), "session", "phone").is_err());
        assert_eq!(fs::read(&path).unwrap(), vec![1, 2, 3, 4]);
        assert!(uploads.path(&id, "other", "phone").is_err());
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn session_list_shares_activity_and_control_without_reading_or_extending_the_lease() {
        let state = AppState::new(std::env::temp_dir().join(uuid::Uuid::new_v4().to_string()));
        let mut replay = Replay::opened();
        replay.append(b"terminal output");
        replay.claim("tablet");
        let expiry = replay.expires;
        let expected_activity = replay.last_activity;
        let replay = Arc::new(Mutex::new(replay));
        state.remote_output.lock().unwrap().insert("tab".into(), replay.clone());
        state.remote_sessions.lock().unwrap().insert("tab".into(), json!({"id":"tab","running":true}));
        let rows = session_rows(&state).unwrap();
        assert_eq!(rows[0]["remote_control"], true);
        assert_eq!(rows[0]["last_activity"], expected_activity);
        assert_eq!(rows[0]["phase"], "unknown");
        assert!(rows[0].get("data").is_none());
        assert_eq!(replay.lock().unwrap().expires, expiry);
        replay.lock().unwrap().release();
        assert_eq!(session_rows(&state).unwrap()[0]["remote_control"], false);
        replay.lock().unwrap().claim("phone");
        state.remote_sessions.lock().unwrap().get_mut("tab").unwrap()["running"] = json!(false);
        assert_eq!(session_rows(&state).unwrap()[0]["remote_control"], false);
    }
    #[test]
    fn terminal_activity_tracks_pty_events_without_renewing_control() {
        let mut replay = Replay::opened();
        assert!(replay.last_activity > 0.0);
        replay.last_activity = 1.0;
        replay.claim("tablet");
        let expiry = replay.expires;
        replay.poll_output(&json!({"read_only":true}), "tablet");
        assert_eq!(replay.last_activity, 1.0);
        assert_eq!(replay.expires, expiry);
        replay.append(b"working");
        assert!(replay.last_activity > 1.0);
        replay.last_activity = 1.0;
        replay.process_exited(0);
        assert!(replay.last_activity > 1.0);
    }
    #[test]
    fn restore_only_reuses_a_running_terminal_with_the_exact_reference() {
        let mut row = json!({"id":"terminal","history_ref":"original","running":true});
        assert!(is_running_history(&row, "original"));
        assert!(!is_running_history(&row, "terminal"));
        row["running"] = json!(false);
        assert!(!is_running_history(&row, "original"));
    }
    #[test]
    fn observe_preserves_the_writer_until_explicit_takeover() {
        let mut replay = Replay::default();
        let session = json!({"id":"running-id","running":true,"history_ref":"history-id"});
        replay.append(b"first");
        assert_eq!(replay.open_session("observe", "tablet", &session).unwrap(), session);
        assert!(!replay.has_remote_control());
        assert!(replay.require_control("tablet", None).is_err());
        replay.open_session("attach", "phone", &session).unwrap();
        let expiry = replay.expires;
        replay.open_session("observe", "tablet", &session).unwrap();
        let first = replay.poll_output(&json!({"read_only":true}), "tablet");
        assert_eq!(first["data"], STANDARD.encode(b"first"));
        assert_eq!(first["can_write"], false);
        assert_eq!(first["control_state"], "other_device");
        assert_eq!(replay.owner, "phone");
        assert_eq!(replay.expires, expiry);
        assert!(replay.require_control("tablet", None).is_err());
        replay.append(b"second");
        let next = replay.poll_output(&json!({"read_only":true,"after":first["after"]}), "tablet");
        assert_eq!(next["data"], STANDARD.encode(b"second"));
        replay.open_session("attach", "tablet", &session).unwrap();
        assert!(replay.require_control("phone", None).is_err());
        assert!(replay.require_control("tablet", None).unwrap());
        replay.release();
        assert_eq!(replay.poll_output(&json!({}), "tablet")["control_state"], "desktop");
    }
    #[test]
    fn read_only_poll_cannot_renew_a_shared_client_lease() {
        let mut replay = Replay::default();
        replay.claim("tablet");
        let expiry = Some(Instant::now() + Duration::from_secs(5));
        replay.expires = expiry;
        replay.open_session("observe", "tablet", &json!({"running":true})).unwrap();
        assert_eq!(replay.poll_output(&json!({"read_only":true}), "tablet")["can_write"], false);
        assert_eq!(replay.expires, expiry);
        assert_eq!(replay.poll_output(&json!({}), "tablet")["can_write"], true);
        assert!(replay.expires > expiry);
        replay.expires = Some(Instant::now() - Duration::from_secs(1));
        let expired = replay.poll_output(&json!({"read_only":true}), "tablet");
        assert_eq!(expired["control_state"], "read_only");
        assert!(!replay.has_remote_control());
        for op in ["observe", "attach"] {
            assert!(replay.open_session(op, "phone", &json!({"running":false})).is_err());
            assert!(!replay.has_remote_control());
        }
    }
    #[test]
    fn control_state_distinguishes_expiry_takeover_and_detach() {
        let mut buffer = Replay::default();
        assert_eq!(buffer.snapshot(0, "phone")["control_state"], "read_only");
        buffer.claim("phone");
        assert_eq!(buffer.snapshot(0, "phone")["control_state"], "controlled");
        buffer.expires = Some(Instant::now() - Duration::from_secs(1));
        assert_eq!(buffer.snapshot(0, "phone")["control_state"], "expired");
        assert!(!buffer.has_remote_control());
        buffer.claim("phone");
        buffer.release();
        assert_eq!(buffer.snapshot(0, "phone")["control_state"], "desktop");
        buffer.claim("other");
        assert_eq!(buffer.snapshot(0, "phone")["control_state"], "other_device");
        buffer.detach("phone");
        assert_eq!(buffer.snapshot(0, "other")["control_state"], "controlled");
        buffer.detach("other");
        assert_eq!(buffer.snapshot(0, "other")["control_state"], "read_only");
    }
    #[test]
    fn replay_caps_memory_and_tracks_a_single_writer() {
        let mut buffer = Replay::default();
        buffer.append(&vec![65; 1_048_580]);
        assert_eq!(buffer.bytes.len(), 1_048_576);
        let first = buffer.snapshot(0, "phone");
        assert_eq!(first["truncated"], true);
        assert_eq!(first["after"], 65_540);
        buffer.claim("phone");
        assert!(buffer.require_control("phone", Some("one")).unwrap());
        assert!(!buffer.require_control("phone", Some("one")).unwrap());
        assert!(buffer.require_control("other", Some("two")).is_err());
        buffer.release();
        assert!(buffer.require_control("phone", Some("two")).is_err());
        assert_eq!(buffer.snapshot(u64::MAX, "phone")["after"], 1_048_580);
        buffer.process_exited(0);
        assert!(buffer.exit_code.is_none());
        buffer.output_finished();
        assert_eq!(buffer.exit_code, Some(0));
    }
    #[test]
    fn http_rejects_missing_token_and_accepts_framed_request() {
        for authorized in [false, true] {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let address = listener.local_addr().unwrap();
            let sender = thread::spawn(move || {
                let mut stream = TcpStream::connect(address).unwrap();
                let auth = if authorized {
                    "Authorization: Bearer token\r\n"
                } else {
                    ""
                };
                write!(
                    stream,
                    "POST /rpc HTTP/1.1\r\n{auth}Content-Length: 13\r\n\r\n{{\"op\":\"ping\"}}"
                )
                .unwrap();
            });
            let (mut stream, _) = listener.accept().unwrap();
            let result = read_request(&mut stream, "token");
            assert_eq!(result.is_ok(), authorized);
            sender.join().unwrap();
        }
    }
}

#[tauri::command]
pub fn set_remote_enabled(
    app: tauri::AppHandle,
    state: tauri::State<'_, AppState>,
    enabled: bool,
    permissions: Option<std::collections::HashMap<String, String>>,
) -> Result<bool, String> {
    if let Some(ref permissions) = permissions {
        if permissions.iter().any(|(k, v)| {
            !matches!(k.as_str(), "codex" | "claude" | "agy")
                || !matches!(v.as_str(), "restricted" | "standard" | "full" | "dangerous")
        }) {
            return Err("权限设置无效".into());
        }
    }
    state.remote.set(app, enabled)?;
    let mut config = state.config.lock().map_err(|_| "配置不可用")?;
    config.remote_enabled = enabled;
    if !enabled { state.ssh_bridge.stop()?; }
    if let Some(permissions) = permissions {
        config.remote_permissions = permissions;
    }
    crate::write_config(&state.config_path, &config)?;
    Ok(enabled)
}
