use rusqlite::{Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    fs,
    hash::{DefaultHasher, Hash, Hasher},
    io::{BufRead, BufReader},
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};
use uuid::Uuid;

#[derive(Serialize)]
pub struct Conversation {
    pub id: String,
    pub history_ref: String,
    pub client: String,
    pub title: String,
    pub preview: String,
    pub workspace: String,
    pub model: String,
    pub profile_id: String,
    pub profile_name: String,
    pub gateway: String,
    pub updated_at: u64,
    pub scope: String,
    pub archived: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub project_path: Option<String>,
    pub custom_title: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub agy_protocol: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub agy_idle: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fork_source_ref: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fork_source_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fork_source_title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fork_source_profile: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fork_source_model: Option<String>,
    #[serde(skip)]
    pub home: PathBuf,
    #[serde(skip)]
    pub source: PathBuf,
    #[serde(skip)]
    pub key_fingerprint: String,
    #[serde(skip)]
    pub configured_model: String,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize)]
#[serde(default)]
struct HistoryMetadata {
    version: u32,
    sessions: HashMap<String, SessionMetadata>,
    projects: Vec<HistoryProject>,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize)]
#[serde(default)]
struct SessionMetadata {
    title: Option<String>,
    project_id: Option<String>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct HistoryProject {
    pub id: String,
    pub name: String,
    pub parent_id: Option<String>,
    #[serde(default)]
    pub archived: bool,
    #[serde(default, skip_deserializing)]
    pub parent_archived: bool,
}

fn metadata_path(root: &Path) -> PathBuf { root.join("history-metadata.json") }

fn load_metadata(root: &Path) -> HistoryMetadata {
    fs::read(metadata_path(root)).ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_else(|| HistoryMetadata { version: 1, ..Default::default() })
}

fn save_metadata(root: &Path, metadata: &HistoryMetadata) -> Result<(), String> {
    if root.is_symlink() { return Err("历史元数据路径无效".into()); }
    fs::create_dir_all(root).map_err(|_| "无法创建历史元数据目录")?;
    let path = metadata_path(root);
    let temporary = path.with_extension("json.tmp");
    fs::write(&temporary, serde_json::to_vec_pretty(metadata).map_err(|_| "无法编码历史元数据")?)
        .map_err(|_| "无法保存历史元数据")?;
    fs::rename(&temporary, &path).map_err(|_| "无法替换历史元数据".to_owned())
}

fn project_path(project_id: &str, projects: &HashMap<String, HistoryProject>) -> Option<String> {
    let mut names = Vec::new();
    let mut current = Some(project_id.to_owned());
    let mut seen = HashSet::new();
    while let Some(id) = current {
        if !seen.insert(id.clone()) { return None; }
        let project = projects.get(&id)?;
        names.push(project.name.clone());
        current = project.parent_id.clone();
        if names.len() > 100 { return None; }
    }
    names.reverse();
    Some(names.join(" / "))
}

fn apply_metadata(root: &Path, rows: &mut [Conversation]) {
    let metadata = load_metadata(root);
    let projects = metadata.projects.iter().cloned().map(|project| (project.id.clone(), project)).collect::<HashMap<_, _>>();
    for row in rows {
        let Some(entry) = metadata.sessions.get(&row.history_ref) else { continue };
        if let Some(title) = entry.title.as_deref().filter(|title| !title.trim().is_empty()) {
            row.title = title.to_owned();
            row.custom_title = true;
        }
        row.project_id = entry.project_id.clone();
        row.project_path = entry.project_id.as_deref().and_then(|id| project_path(id, &projects));
    }
}

// Desktop commands and SSH requests both update the same metadata document.
static METADATA_WRITE: std::sync::Mutex<()> = std::sync::Mutex::new(());

fn archived_ancestor<'a>(projects: &'a [HistoryProject], mut id: Option<&'a str>) -> bool {
    let mut seen = HashSet::new();
    while let Some(project) = id.and_then(|id| projects.iter().find(|p| p.id == id)) {
        if project.archived { return true; }
        if !seen.insert(&project.id) { break; }
        id = project.parent_id.as_deref();
    }
    false
}

pub fn list_projects(root: &Path) -> Vec<HistoryProject> {
    let projects = load_metadata(root).projects;
    projects.iter().cloned().map(|mut project| {
        project.parent_archived = archived_ancestor(&projects, project.parent_id.as_deref());
        project.archived |= project.parent_archived;
        project
    }).collect()
}

pub fn archive_project(root: &Path, project_id: &str, archived: bool) -> Result<(), String> {
    let _guard = METADATA_WRITE.lock().map_err(|_| "历史项目暂时不可用")?;
    let mut metadata = load_metadata(root);
    let project = metadata.projects.iter_mut().find(|p| p.id == project_id).ok_or("项目不存在")?;
    project.archived = archived;
    save_metadata(root, &metadata)
}

pub fn rename_session(root: &Path, reference: &str, title: &str) -> Result<(), String> {
    let title = title.trim();
    if reference.is_empty() || title.is_empty() || title.chars().count() > 180 { return Err("对话名称不能为空且不能超过 180 个字符".into()); }
    let _guard = METADATA_WRITE.lock().map_err(|_| "历史项目暂时不可用")?;
    let mut metadata = load_metadata(root);
    metadata.sessions.entry(reference.to_owned()).or_default().title = Some(title.to_owned());
    save_metadata(root, &metadata)
}

pub fn create_project(root: &Path, name: &str, parent_id: Option<String>) -> Result<HistoryProject, String> {
    let name = name.trim();
    if name.is_empty() || name.chars().count() > 120 { return Err("项目名称不能为空且不能超过 120 个字符".into()); }
    let _guard = METADATA_WRITE.lock().map_err(|_| "历史项目暂时不可用")?;
    let mut metadata = load_metadata(root);
    if let Some(parent) = parent_id.as_deref() {
        if archived_ancestor(&metadata.projects, Some(parent)) { return Err("请先取消项目归档".into()); }
        if !metadata.projects.iter().any(|project| project.id == parent) { return Err("父项目不存在".into()); }
    }
    let project = HistoryProject { id: Uuid::new_v4().to_string(), name: name.to_owned(), parent_id, archived: false, parent_archived: false };
    metadata.projects.push(project.clone());
    save_metadata(root, &metadata)?;
    Ok(project)
}

pub fn rename_project(root: &Path, project_id: &str, name: &str) -> Result<(), String> {
    let name = name.trim();
    if name.is_empty() || name.chars().count() > 120 { return Err("项目名称不能为空且不能超过 120 个字符".into()); }
    let _guard = METADATA_WRITE.lock().map_err(|_| "历史项目暂时不可用")?;
    let mut metadata = load_metadata(root);
    let project = metadata.projects.iter_mut().find(|project| project.id == project_id).ok_or("项目不存在")?;
    project.name = name.to_owned();
    save_metadata(root, &metadata)
}

pub fn delete_project(root: &Path, project_id: &str) -> Result<(), String> {
    let _guard = METADATA_WRITE.lock().map_err(|_| "历史项目暂时不可用")?;
    let mut metadata = load_metadata(root);
    if metadata.projects.iter().any(|project| project.parent_id.as_deref() == Some(project_id)) { return Err("请先移除子项目".into()); }
    if !metadata.projects.iter().any(|project| project.id == project_id) { return Err("项目不存在".into()); }
    metadata.projects.retain(|project| project.id != project_id);
    for entry in metadata.sessions.values_mut() {
        if entry.project_id.as_deref() == Some(project_id) { entry.project_id = None; }
    }
    save_metadata(root, &metadata)
}

pub fn assign_session_project(root: &Path, reference: &str, project_id: Option<String>) -> Result<(), String> {
    let _guard = METADATA_WRITE.lock().map_err(|_| "历史项目暂时不可用")?;
    let mut metadata = load_metadata(root);
    if let Some(project) = project_id.as_deref() {
        if archived_ancestor(&metadata.projects, Some(project)) { return Err("请先取消项目归档".into()); }
        if !metadata.projects.iter().any(|item| item.id == project) { return Err("项目不存在".into()); }
    }
    let entry = metadata.sessions.entry(reference.to_owned()).or_default();
    entry.project_id = project_id;
    if entry.title.is_none() && entry.project_id.is_none() { metadata.sessions.remove(reference); }
    save_metadata(root, &metadata)
}

fn text(value: &Value) -> &str {
    value.as_str().unwrap_or("")
}

fn content_text(value: &Value) -> String {
    match value {
        Value::String(value) => value.clone(),
        Value::Array(parts) => parts.iter().map(content_text).filter(|part| !part.is_empty()).collect::<Vec<_>>().join(" "),
        Value::Object(fields) => fields.get("text").and_then(Value::as_str).map(str::to_owned)
            .or_else(|| fields.get("content").map(content_text)).unwrap_or_default(),
        _ => String::new(),
    }
}

const WRAPPER_TAGS: [&str; 10] = [
    "environment_context",
    "system-reminder",
    "local-command-caveat",
    "INSTRUCTIONS",
    "skills_instructions",
    "permissions instructions",
    "subagent_notification",
    "turn_aborted",
    "user_instructions",
    "collaboration_mode",
];

fn preview(content: &Value) -> String {
    let mut raw = content_text(content);
    for tag in WRAPPER_TAGS {
        let open = format!("<{tag}>");
        let close = format!("</{tag}>");
        while let Some(start) = raw.find(&open) {
            let end = raw[start..].find(&close).map(|offset| start + offset + close.len()).unwrap_or(raw.len());
            raw.replace_range(start..end, " ");
        }
    }
    raw = raw.lines().filter(|line| {
        let trimmed = line.trim().trim_start_matches('#').trim();
        !trimmed.to_ascii_lowercase().starts_with("agents.md instructions")
    }).collect::<Vec<_>>().join("\n");
    let cleaned = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    let lowercase = cleaned.to_ascii_lowercase();
    if WRAPPER_TAGS.iter().any(|tag| lowercase.starts_with(&format!("<{}>", tag.to_ascii_lowercase()))) {
        return String::new();
    }
    let normalized = lowercase.trim_matches(|character: char| " .:;()[]".contains(character));
    if ["none", "null", "undefined", "n/a", "untitled"].contains(&normalized) {
        return String::new();
    }
    cleaned.chars().take(180).collect()
}

fn codex_thread_names(home: &Path) -> HashMap<String, String> {
    let mut names = HashMap::new();
    if home.is_symlink() { return names; }
    let index_path = home.join("session_index.jsonl");
    if let Ok(meta) = fs::symlink_metadata(&index_path)
        && meta.is_file()
        && !meta.file_type().is_symlink()
        && meta.len() <= 16 * 1024 * 1024
        && let Ok(file) = fs::File::open(&index_path)
    {
        for line in BufReader::new(file).lines().map_while(Result::ok) {
            let Ok(data) = serde_json::from_str::<Value>(&line) else { continue };
            let Some(id) = data["id"].as_str() else { continue };
            if Uuid::parse_str(id).map(|u| u.to_string()).as_deref() != Ok(id) { continue; }
            let label = preview(&data["thread_name"]);
            if !label.is_empty() {
                names.insert(id.to_owned(), label);
            }
        }
    }
    // Fallback to highest state_<n>.sqlite threads.name (not threads.title, which holds raw first prompt).
    let mut state_dbs: Vec<(u64, PathBuf)> = Vec::new();
    if let Ok(entries) = fs::read_dir(home) {
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(s) = name.to_str() else { continue };
            if let Some(num) = s.strip_prefix("state_").and_then(|rest| rest.strip_suffix(".sqlite"))
                && let Ok(ver) = num.parse::<u64>()
                && entry.file_type().is_ok_and(|ft| ft.is_file() && !ft.is_symlink())
            {
                state_dbs.push((ver, entry.path()));
            }
        }
    }
    if let Some((_, db_path)) = state_dbs.into_iter().max_by_key(|(v, _)| *v)
        && let Ok(con) = Connection::open_with_flags(&db_path, OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX)
    {
        let _ = con.busy_timeout(std::time::Duration::from_millis(250));
        if let Ok(mut stmt) = con.prepare("SELECT id, name FROM threads WHERE name IS NOT NULL AND trim(name) != ''")
            && let Ok(rows) = stmt.query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)))
        {
            for (id, raw_name) in rows.flatten() {
                if !names.contains_key(&id)
                    && Uuid::parse_str(&id).map(|u| u.to_string()).as_deref() == Ok(id.as_str())
                {
                    let label = preview(&Value::String(raw_name));
                    if !label.is_empty() {
                        names.insert(id, label);
                    }
                }
            }
        }
    }
    names
}

fn candidates(directory: &Path, depth: u8, files: &mut Vec<(SystemTime, PathBuf)>) {
    if directory.is_symlink() {
        return;
    }
    let Ok(entries) = fs::read_dir(directory) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(kind) = entry.file_type() else { continue };
        if kind.is_dir() && depth > 0 {
            candidates(&path, depth - 1, files);
        } else if kind.is_file() && path.extension().is_some_and(|ext| ext == "jsonl") {
            if let Some(metadata) = entry.metadata().ok().filter(|metadata| metadata.len() <= 64 * 1024 * 1024) {
                if let Ok(modified) = metadata.modified() {
                    files.push((modified, path));
                }
            }
        }
    }
}

fn read(client: &str, home: PathBuf, path: &Path, updated: SystemTime,
        profile_id: &str, scope: &str, thread_names: Option<&HashMap<String, String>>) -> Option<Conversation> {
    let file = fs::File::open(path).ok()?;
    let manifest = profile_manifest(&home);
    let stem = path.file_stem()?.to_str()?;
    if is_imported(&manifest, stem) {
        return None;
    }
    let mut hash = DefaultHasher::new();
    (client, path).hash(&mut hash);
    let mut claude_custom_title = String::new();
    let mut claude_ai_title = String::new();
    let mut claude_summary = String::new();
    let is_branch_home = home.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.starts_with("branch-"));
    let fallback_parent_id = is_branch_home.then(|| {
        manifest["imported_sessions"].as_array().and_then(|arr| arr.first()).and_then(Value::as_str).map(str::to_owned)
    }).flatten();
    let opt_str = |v: &Value| v.as_str().map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned);
    let fork_source_ref = is_branch_home.then(|| opt_str(&manifest["fork_source_ref"])).flatten();
    let fork_source_id = is_branch_home.then(|| opt_str(&manifest["fork_source_id"]).or(fallback_parent_id)).flatten();
    let fork_source_title = is_branch_home.then(|| {
        let raw = manifest.get("fork_source_title").filter(|v| !v.is_null()).unwrap_or(&manifest["branch_title"]);
        let t = preview(raw);
        (!t.is_empty()).then_some(t)
    }).flatten();
    let fork_source_profile = is_branch_home.then(|| opt_str(&manifest["fork_source_profile"])).flatten();
    let fork_source_model = is_branch_home.then(|| opt_str(&manifest["fork_source_model"])).flatten();
    let mut row = Conversation {
        id: String::new(), history_ref: format!("{:016x}", hash.finish()),
        client: client.into(), title: String::new(), preview: String::new(), workspace: String::new(),
        model: String::new(),
        profile_id: if scope == "global" { "global" } else { manifest["profile_id"].as_str().unwrap_or(profile_id) }.into(),
        profile_name: if scope == "global" { "系统全局".into() } else { text(&manifest["profile_name"]).into() },
        gateway: text(&manifest["gateway"]).into(),
        updated_at: updated.duration_since(UNIX_EPOCH).unwrap_or_default().as_secs(), home,
        source: path.to_owned(),
        scope: scope.into(), archived: false,
        project_id: None, project_path: None, custom_title: false, agy_protocol: None, agy_idle: None,
        fork_source_ref, fork_source_id, fork_source_title, fork_source_profile, fork_source_model,
        key_fingerprint: text(&manifest["key_fingerprint"]).into(),
        configured_model: text(&manifest["model"]).into(),
    };
    for line in BufReader::new(file).lines().map_while(Result::ok) {
        let Ok(data) = serde_json::from_str::<Value>(&line) else { continue };
        let kind = text(&data["type"]);
        if client == "codex" {
            let payload = &data["payload"];
            match kind {
                "session_meta" if row.id.is_empty() => {
                    row.id = payload["id"].as_str().or(payload["session_id"].as_str())?.into();
                    row.workspace = text(&payload["cwd"]).into();
                }
                "turn_context" => {
                    if payload["model"].is_string() { row.model = text(&payload["model"]).into(); }
                    if row.title.is_empty() {
                        let summary = preview(&payload["summary"]);
                        if !summary.is_empty() { row.title = summary; }
                    }
                }
                "response_item" | "event_msg" => {
                    let message = payload.get("message").unwrap_or(payload);
                    let is_user = message["role"] == "user" || payload["role"] == "user"
                        || (kind == "event_msg" && payload["type"] == "user_message");
                    if is_user {
                        let content = message.get("content").or_else(|| payload.get("content"))
                            .or_else(|| payload.get("message")).unwrap_or(&Value::Null);
                        let candidate = preview(content);
                        if !candidate.is_empty() {
                            row.preview = candidate.clone();
                            if row.title.is_empty() { row.title = candidate; }
                        }
                    }
                }
                _ => {}
            }
        } else if matches!(kind, "custom-title" | "ai-title" | "summary")
            && data["sessionId"].as_str().is_none_or(|sid| sid == stem)
        {
            match kind {
                "custom-title" => {
                    let candidate = preview(data.get("customTitle").or_else(|| data.get("title")).unwrap_or(&Value::Null));
                    if !candidate.is_empty() { claude_custom_title = candidate; }
                }
                "ai-title" => {
                    let candidate = preview(data.get("aiTitle").or_else(|| data.get("title")).unwrap_or(&Value::Null));
                    if !candidate.is_empty() { claude_ai_title = candidate; }
                }
                "summary" => {
                    let candidate = preview(data.get("summary").or_else(|| data.get("title")).unwrap_or(&Value::Null));
                    if !candidate.is_empty() { claude_summary = candidate; }
                }
                _ => {}
            }
        } else if data["sessionId"] == stem && data["isSidechain"] != true {
            row.id = stem.into();
            if row.workspace.is_empty() {
                row.workspace = text(&data["cwd"]).into();
            }
            if kind == "assistant" && data["message"]["model"].is_string() {
                row.model = text(&data["message"]["model"]).into();
            } else if kind == "user" && data["isMeta"] != true {
                let candidate = preview(&data["message"]["content"]);
                if !candidate.is_empty() {
                    row.preview = candidate.clone();
                    if row.title.is_empty() { row.title = candidate; }
                }
            }
        }
    }
    if client == "codex" {
        if let Some(indexed) = thread_names.and_then(|map| map.get(&row.id)) {
            row.title = indexed.clone();
        } else if row.title.is_empty() {
            row.title = preview(&manifest["branch_title"]);
        }
    } else if !claude_custom_title.is_empty() {
        row.title = claude_custom_title;
    } else if !claude_ai_title.is_empty() {
        row.title = claude_ai_title;
    } else if !claude_summary.is_empty() {
        row.title = claude_summary;
    }
    let uuid = Uuid::parse_str(&row.id).ok()?;
    if uuid.to_string() != row.id || row.title.is_empty()
        || (client == "codex" && (!stem.starts_with("rollout-") || !stem.ends_with(&format!("-{}", row.id)))) {
        return None;
    }
    if row.model.is_empty() {
        row.model = text(&manifest["model"]).into();
    }
    if row.configured_model.is_empty() {
        row.configured_model = row.model.clone();
    }
    Some(row)
}

fn profile_manifest(home: &Path) -> Value {
    fs::read(home.join("workbench-profile.json")).ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default()
}

fn is_imported(manifest: &Value, stem: &str) -> bool {
    manifest["imported_sessions"].as_array().into_iter().flatten()
        .filter_map(Value::as_str).any(|id| stem.ends_with(id))
}

pub fn branch_usage_context(home: &Path, path: &Path) -> (bool, Value) {
    if !home.file_name().and_then(|name| name.to_str()).is_some_and(|name| name.starts_with("branch-")) {
        return (false, Value::Null);
    }
    let manifest = profile_manifest(home);
    let imported = path.file_stem().and_then(|stem| stem.to_str())
        .is_some_and(|stem| is_imported(&manifest, stem));
    (imported, manifest)
}

pub fn stage_branch(
    entry: &Conversation, root: &Path, profile_id: &str, profile_name: &str,
    model: &str, gateway: &str, fingerprint: &str,
) -> Result<(PathBuf, PathBuf), String> {
    let relative = entry.source.strip_prefix(&entry.home).map_err(|_| "历史路径无效")?;
    let mut inputs = vec![(entry.id.clone(), entry.source.clone())];
    if entry.client == "codex" {
        let mut files = Vec::new();
        candidates(&entry.home.join("sessions"), 3, &mut files);
        let mut seen = HashSet::from([entry.id.clone()]);
        let mut current = entry.source.clone();
        loop {
            let first = BufReader::new(fs::File::open(&current).map_err(|_| "无法读取 Codex 历史")?)
                .lines().next().and_then(Result::ok)
                .and_then(|line| serde_json::from_str::<Value>(&line).ok())
                .ok_or("Codex 会话元数据无效")?;
            let base = &first["payload"]["history_base"];
            if base.is_null() {
                break;
            }
            let id = base["thread_id"].as_str().ok_or("Codex 父会话标识无效")?;
            if Uuid::parse_str(id).is_err() || seen.len() >= 100 || !seen.insert(id.to_string()) {
                return Err("Codex 会话的父历史无法解析".into());
            }
            let suffix = format!("-{id}");
            let mut matches = files.iter().filter(|(_, path)| {
                path.file_stem().and_then(|stem| stem.to_str())
                    .is_some_and(|stem| stem.starts_with("rollout-") && stem.ends_with(&suffix))
            });
            let (_, path) = matches.next().ok_or("Codex 分支缺少可读取的父历史")?;
            if matches.next().is_some() {
                return Err("发现多条 Codex 父历史，已停止恢复".into());
            }
            current = path.clone();
            inputs.push((id.to_owned(), current.clone()));
        }
    }
    let branch = root.join(&entry.client).join(format!("branch-{}", Uuid::new_v4()));
    let seed = branch.join(relative);
    let result = (|| -> std::io::Result<()> {
        for (_, path) in &inputs {
            let destination = branch.join(path.strip_prefix(&entry.home).map_err(|_| std::io::ErrorKind::InvalidInput)?);
            fs::create_dir_all(destination.parent().ok_or(std::io::ErrorKind::InvalidInput)?)?;
            fs::copy(path, destination)?;
        }
        let inherited_through = if entry.client == "claude" {
            BufReader::new(fs::File::open(&seed)?).lines().map_while(Result::ok)
                .filter_map(|line| serde_json::from_str::<Value>(&line).ok())
                .filter(|row| row["type"] == "assistant")
                .filter_map(|row| row["timestamp"].as_str().map(str::to_owned))
                .max().unwrap_or_default()
        } else { String::new() };
        let manifest = serde_json::json!({
            "profile_id": profile_id, "profile_name": profile_name, "model": model,
            "gateway": gateway, "branch_title": entry.title,
            "fork_source_ref": entry.history_ref,
            "fork_source_id": entry.id,
            "fork_source_title": entry.title,
            "fork_source_profile": entry.profile_name,
            "fork_source_model": entry.model,
            "inherited_through": inherited_through,
            "key_fingerprint": fingerprint,
            "imported_sessions": inputs.iter().map(|(id, _)| id).collect::<Vec<_>>(),
        });
        fs::write(branch.join("workbench-profile.json"), manifest.to_string())
    })();
    if let Err(error) = result {
        let _ = fs::remove_dir_all(&branch);
        return Err(format!("无法准备对话分支：{error}"));
    }
    Ok((branch, seed))
}

pub fn scan(root: &Path) -> Vec<Conversation> {
    scan_matching(root, None)
}

// Only parse matching rollouts. Do not substitute the newest session, even
// when two homes contain the same thread ID (e.g. an imported branch).
pub(super) fn resume_candidates(root: &Path, id: &str) -> Vec<Conversation> {
    let mut homes = Vec::new();
    let base = root.join("codex");
    if crate::agy::safe_path(root, &base) {
        for home in fs::read_dir(&base).into_iter().flatten().flatten() {
            if home.file_type().is_ok_and(|t| t.is_dir()) {
                let scope = if home.file_name() == crate::official::PROFILE { "official" } else { "workbench" };
                homes.push((home.path(), scope));
            }
        }
    }
    if let Some(system) = crate::live_session::system_home().filter(|h| !h.starts_with(&base)) {
        homes.push((system, "global"));
    }
    let mut rows = Vec::new();
    for (home, scope) in homes {
        let mut files = Vec::new();
        if !crate::agy::safe_path(home.parent().unwrap_or(&home), &home.join("sessions")) { continue; }
        candidates(&home.join("sessions"), 3, &mut files);
        let names = codex_thread_names(&home);
        for (updated, path) in files {
            if !path.file_stem().and_then(|s| s.to_str()).is_some_and(|s| s.ends_with(id))
                || !crate::agy::safe_path(&home, &path) { continue; }
            let Some(mut row) = read("codex", home.clone(), &path, updated, "", scope, Some(&names)) else { continue };
            if row.id != id { continue; }
            if scope == "official" { row.profile_id = crate::official::PROFILE.into(); }
            rows.push(row);
        }
    }
    rows
}

fn scan_matching(root: &Path, workspace: Option<&Path>) -> Vec<Conversation> {
    let target = workspace.and_then(|path| fs::canonicalize(path).ok());
    if workspace.is_some() && target.is_none() { return Vec::new() }
    let mut found = Vec::new();
    for (client, folder, depth) in [("codex", "sessions", 3), ("claude", "projects", 1)] {
        let root = root.join(client);
        if root.is_symlink() { continue; }
        let Ok(homes) = root.read_dir() else { continue };
        for home in homes.flatten() {
            if !home.file_type().is_ok_and(|kind| kind.is_dir()) { continue; }
            let mut files = Vec::new();
            candidates(&home.path().join(folder), depth, &mut files);
            for (updated, path) in files {
                if client == "claude" && path.parent().and_then(Path::parent) != Some(home.path().join(folder).as_path()) {
                    continue;
                }
                found.push((updated, client, home.path(), path, home.file_name()));
            }
        }
    }
    found.sort_unstable_by(|a, b| b.0.cmp(&a.0).then_with(|| a.3.cmp(&b.3)));
    let mut codex_names: HashMap<PathBuf, HashMap<String, String>> = HashMap::new();
    let mut rows: Vec<_> = found.into_iter().filter_map(|(updated, client, home, path, profile)| {
        let official = client == "codex" && profile == crate::official::PROFILE;
        let names = (client == "codex").then(|| codex_names.entry(home.clone()).or_insert_with(|| codex_thread_names(&home)) as &HashMap<String, String>);
        let mut row = read(client, home, &path, updated, &profile.to_string_lossy(), "workbench", names)?;
        if official {
            row.scope = "official".into();
            row.profile_id = crate::official::PROFILE.into();
            row.profile_name = "Codex 官方账号".into();
            row.gateway.clear();
            row.key_fingerprint.clear();
        }
        let matches = target.as_ref().map_or(true, |target| {
            fs::canonicalize(&row.workspace).is_ok_and(|path| canonical_paths_equal(&path, target))
        });
        matches.then_some(row)
    }).take(1000).collect();
    crate::agy::scan_workbench(root, workspace, &mut rows);
    rows.sort_unstable_by(|a, b| b.updated_at.cmp(&a.updated_at).then_with(|| a.source.cmp(&b.source)));
    rows.truncate(1000);
    rows
}

fn user_home() -> Option<PathBuf> {
    std::env::var_os("USERPROFILE").or_else(|| std::env::var_os("HOME")).map(PathBuf::from)
}

/// Scan system-level client homes only for the explicit import action.
fn scan_global_matching(workspace: Option<&Path>) -> Vec<Conversation> {
    let Some(home) = user_home() else { return Vec::new() };
    let mut found = Vec::new();
    for (client, client_home, folder, depth) in [
        ("codex", home.join(".codex"), "sessions", 3u8),
        ("claude", home.join(".claude"), "projects", 1u8),
    ] {
        if client_home.is_symlink() { continue; }
        let mut files = Vec::new();
        candidates(&client_home.join(folder), depth, &mut files);
        let names = (client == "codex").then(|| codex_thread_names(&client_home));
        for (updated, path) in files {
            if client == "claude" && path.parent().and_then(Path::parent) != Some(client_home.join(folder).as_path()) {
                continue;
            }
            if let Some(row) = read(client, client_home.clone(), &path, updated, "global", "global", names.as_ref()) {
                found.push(row);
            }
        }
    }
    crate::agy::scan_system(&home, workspace, &mut found);
    found.sort_unstable_by(|a, b| b.updated_at.cmp(&a.updated_at).then_with(|| a.source.cmp(&b.source)));
    found.into_iter().filter(|row| workspace.is_none_or(|target| same_workspace(Path::new(&row.workspace), target))).take(1000).collect()
}

pub fn scan_global() -> Vec<Conversation> {
    scan_global_matching(None)
}

pub fn scan_all(root: &Path) -> Vec<Conversation> {
    let mut rows = scan(root);
    rows.extend(scan_global());
    rows.sort_unstable_by(|a, b| b.updated_at.cmp(&a.updated_at).then_with(|| a.source.cmp(&b.source)));
    let mut rows = annotate_archives(root, rows.into_iter().take(1000).collect());
    apply_metadata(root, &mut rows);
    rows
}

pub fn scan_project(root: &Path, workspace: &Path) -> Vec<Conversation> {
    let mut rows = scan_workspace(root, workspace);
    rows.extend(scan_global_matching(Some(workspace)));
    rows.sort_unstable_by(|a, b| b.updated_at.cmp(&a.updated_at).then_with(|| a.source.cmp(&b.source)));
    let mut rows = annotate_archives(root, rows);
    apply_metadata(root, &mut rows);
    rows
}

fn archive_marker(root: &Path, row: &Conversation) -> PathBuf {
    let identity = format!("{}\0{}", row.client, row.source.to_string_lossy());
    root.join("history-archive").join(format!("{:x}.json", Sha256::digest(identity.as_bytes())))
}

fn annotate_archives(root: &Path, mut rows: Vec<Conversation>) -> Vec<Conversation> {
    for row in &mut rows {
        let marker = archive_marker(root, row);
        row.archived = !marker.is_symlink() && marker.is_file();
    }
    rows
}

pub fn set_archived(root: &Path, reference: &str, id: &str, client: &str, archived: bool) -> Result<(), String> {
    let row = scan_all(root).into_iter().find(|row| row.history_ref == reference && row.id == id && row.client == client)
        .ok_or("找不到这条对话，请刷新历史列表")?;
    let marker = archive_marker(root, &row);
    let directory = marker.parent().ok_or("归档路径无效")?;
    if directory.is_symlink() || marker.is_symlink() { return Err("归档状态路径无效".into()); }
    if archived {
        fs::create_dir_all(directory).map_err(|_| "无法创建归档状态目录")?;
        fs::write(&marker, b"{\"version\":1}").map_err(|_| "无法保存归档状态")?;
    } else {
        match fs::remove_file(marker) {
            Ok(()) => {},
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {},
            Err(_) => return Err("无法取消归档".into()),
        }
    }
    Ok(())
}

pub fn scan_workspace(root: &Path, workspace: &Path) -> Vec<Conversation> {
    scan_matching(root, Some(workspace))
}

pub fn same_workspace(first: &Path, second: &Path) -> bool {
    let (Ok(first), Ok(second)) = (fs::canonicalize(first), fs::canonicalize(second)) else { return false };
    canonical_paths_equal(&first, &second)
}

pub fn can_resume_in_place(entry: &Conversation, profile_id: &str, model: &str, gateway: &str,
                            fingerprint: &str) -> bool {
    entry.scope == "workbench"
        && !profile_id.is_empty()
        && entry.profile_id == profile_id
        && !entry.configured_model.is_empty()
        && entry.configured_model == model
        && !gateway.is_empty() && entry.gateway == gateway
        && (entry.key_fingerprint.is_empty() || entry.key_fingerprint == fingerprint)
}

pub fn configuration_home(root: &Path, client: &str, profile_id: &str, model: &str,
                          gateway: &str, workspace: &Path, fingerprint: &str) -> PathBuf {
    let identity = serde_json::json!([profile_id, model, gateway, workspace, fingerprint]);
    let hash = format!("{:x}", Sha256::digest(identity.to_string().as_bytes()));
    root.join(client).join(format!("scope-{}", &hash[..24]))
}

pub fn launch_home(source: Option<&Conversation>, branch: Option<&(PathBuf, PathBuf)>,
                   default: PathBuf) -> PathBuf {
    branch.map(|(home, _)| home.clone())
        .or_else(|| source.map(|entry| entry.home.clone())).unwrap_or(default)
}

pub fn record_profile(home: &Path, profile_id: &str, profile_name: &str, model: &str,
                      gateway: &str, fingerprint: &str) -> Result<(), String> {
    fs::create_dir_all(home).map_err(|error| error.to_string())?;
    let manifest = serde_json::json!({"profile_id": profile_id, "profile_name": profile_name,
        "model": model, "gateway": gateway, "key_fingerprint": fingerprint});
    fs::write(home.join("workbench-profile.json"), manifest.to_string())
        .map_err(|error| format!("保存会话来源失败：{error}"))
}

fn canonical_paths_equal(first: &Path, second: &Path) -> bool {
    #[cfg(windows)]
    { first.to_string_lossy().eq_ignore_ascii_case(&second.to_string_lossy()) }
    #[cfg(not(windows))]
    { first == second }
}

#[cfg(test)]
mod tests {
    use super::{can_resume_in_place, configuration_home, launch_home, preview, scan_workspace, Conversation};
    use serde_json::json;
    use std::{fs, path::PathBuf};
    use uuid::Uuid;

    #[test]
    fn project_archive_inheritance_preserves_session_metadata() {
        use super::{archive_project, assign_session_project, create_project, delete_project, list_projects, load_metadata, rename_session};

        let root = std::env::temp_dir().join(Uuid::new_v4().to_string());
        let parent = create_project(&root, "Research", None).unwrap();
        let child = create_project(&root, "Experiment", Some(parent.id.clone())).unwrap();
        let reference = "test-history-ref";
        rename_session(&root, reference, "Lab notes").unwrap();
        assign_session_project(&root, reference, Some(child.id.clone())).unwrap();

        archive_project(&root, &child.id, true).unwrap();
        archive_project(&root, &parent.id, true).unwrap();
        let projects = list_projects(&root);
        assert!(projects.iter().all(|p| p.archived));
        assert!(projects.iter().find(|p| p.id == child.id).unwrap().parent_archived);
        assert!(assign_session_project(&root, "other", Some(child.id.clone())).is_err());
        assert!(delete_project(&root, &parent.id).is_err());

        archive_project(&root, &parent.id, false).unwrap();
        let projects = list_projects(&root);
        let restored_child = projects.iter().find(|p| p.id == child.id).unwrap();
        assert!(restored_child.archived && !restored_child.parent_archived);
        delete_project(&root, &child.id).unwrap();
        let metadata = load_metadata(&root);
        assert_eq!(metadata.sessions[reference].title.as_deref(), Some("Lab notes"));
        assert!(metadata.sessions[reference].project_id.is_none());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn instructions_are_not_a_conversation_title() {
        let prelude = "# AGENTS.md instructions for /Users/tester/research\n<INSTRUCTIONS>Local tool rules</INSTRUCTIONS>\n<environment_context>Settings</environment_context>";
        assert_eq!(preview(&json!(prelude)), "");
        assert_eq!(preview(&json!(format!("{prelude}\nOrganize this library"))), "Organize this library");
    }

    #[test]
    fn codex_and_claude_ai_titles_take_precedence_until_manual_rename() {
        let root = std::env::temp_dir().join(format!("workbench-titles-{}", Uuid::new_v4()));
        let codex_home = root.join("codex/p1");
        let sid = "01a1ec86-bf14-70f2-8144-874b179beb72";
        let rollout = codex_home.join(format!("sessions/2026/12/25/rollout-test-{sid}.jsonl"));
        fs::create_dir_all(rollout.parent().unwrap()).unwrap();
        let workspace = root.join("proj");
        fs::create_dir_all(&workspace).unwrap();
        fs::write(&rollout, format!(
            "{}\n{}\n",
            json!({"type": "session_meta", "payload": {"id": sid, "cwd": workspace.to_string_lossy()}}),
            json!({"type": "response_item", "payload": {"role": "user", "content": "# AGENTS.md instructions for /work\n<INSTRUCTIONS>rules</INSTRUCTIONS>\n原始第一条长问题"}}),
        )).unwrap();
        fs::write(codex_home.join("session_index.jsonl"), format!(
            "{}\n{}\n",
            json!({"id": sid, "thread_name": "旧标题"}),
            json!({"id": sid, "thread_name": "查找未拆封实验数据的存放位置"}),
        )).unwrap();

        let claude_home = root.join("claude/p1");
        let csid = "22222222-2222-4222-8222-222222222222";
        let claude_log = claude_home.join(format!("projects/demo/{csid}.jsonl"));
        fs::create_dir_all(claude_log.parent().unwrap()).unwrap();
        fs::write(&claude_log, format!(
            "{}\n{}\n{}\n",
            json!({"type": "user", "sessionId": csid, "cwd": workspace.to_string_lossy(), "message": {"role": "user", "content": "原始提示词"}}),
            json!({"type": "summary", "summary": "旧摘要"}),
            json!({"type": "ai-title", "sessionId": csid, "aiTitle": "Claude AI 标题"}),
        )).unwrap();

        let rows = scan_workspace(&root, &workspace);
        let codex_row = rows.iter().find(|r| r.client == "codex").unwrap();
        let claude_row = rows.iter().find(|r| r.client == "claude").unwrap();
        assert_eq!(codex_row.title, "查找未拆封实验数据的存放位置");
        assert_eq!(claude_row.title, "Claude AI 标题");

        // Fallback to state_5.sqlite threads.name when session_index.jsonl is removed.
        fs::remove_file(codex_home.join("session_index.jsonl")).unwrap();
        let con = super::Connection::open(codex_home.join("state_5.sqlite")).unwrap();
        con.execute("CREATE TABLE threads (id TEXT PRIMARY KEY, name TEXT, title TEXT)", []).unwrap();
        con.execute("INSERT INTO threads VALUES (?1, ?2, ?3)", [sid, "SQLite 概括", "原始长问题"]).unwrap();
        drop(con);
        let rows = scan_workspace(&root, &workspace);
        let codex_row = rows.iter().find(|r| r.client == "codex").unwrap();
        assert_eq!(codex_row.title, "SQLite 概括");

        // Manual workbench rename overrides AI title.
        super::rename_session(&root, &codex_row.history_ref, "手动改名优先").unwrap();
        let mut rows = scan_workspace(&root, &workspace);
        super::apply_metadata(&root, &mut rows);
        let codex_row = rows.iter().find(|r| r.client == "codex").unwrap();
        assert_eq!(codex_row.title, "手动改名优先");
        assert!(codex_row.custom_title);

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn preview_reads_structured_text_and_removes_injected_context() {
        let value = json!([
            {"type": "input_text", "text": "<environment_context>private context</environment_context>"},
            {"type": "input_text", "text": "A real user request"}
        ]);
        assert_eq!(preview(&value), "A real user request");
        assert_eq!(preview(&json!("null")), "");
    }

    #[test]
    fn matching_workbench_history_resumes_without_a_branch() {
        let entry = Conversation {
            id: Uuid::new_v4().to_string(), history_ref: "ref".into(), client: "codex".into(),
            title: "title".into(), preview: "preview".into(), workspace: "/work/project".into(),
            model: "model-a".into(), profile_id: "p-one".into(), profile_name: "One".into(),
            gateway: "https://gateway.test".into(), updated_at: 0, scope: "workbench".into(), archived: false,
            project_id: None, project_path: None, custom_title: false, agy_protocol: None, agy_idle: None,
            fork_source_ref: None, fork_source_id: None, fork_source_title: None, fork_source_profile: None, fork_source_model: None,
            home: PathBuf::from("original/branch-home"), source: PathBuf::new(), key_fingerprint: "key-one".into(),
            configured_model: "model-a".into(),
        };
        assert!(can_resume_in_place(&entry, "p-one", "model-a", "https://gateway.test", "key-one"));
        assert!(!can_resume_in_place(&entry, "p-two", "model-a", "https://gateway.test", "key-one"));
        assert!(!can_resume_in_place(&entry, "p-one", "model-b", "https://gateway.test", "key-one"));
        assert!(!can_resume_in_place(&entry, "p-one", "model-a", "https://other.test", "key-one"));
        assert!(!can_resume_in_place(&entry, "p-one", "model-a", "https://gateway.test", "key-two"));
        let mut alias = entry;
        alias.model = "upstream-model-snapshot".into();
        assert!(can_resume_in_place(&alias, "p-one", "model-a", "https://gateway.test", "key-one"));
        let entry = alias;
        let fallback = PathBuf::from("normal/profile-home");
        assert_eq!(launch_home(Some(&entry), None, fallback.clone()), entry.home);
        let branch = (PathBuf::from("new/branch"), PathBuf::from("new/seed"));
        assert_eq!(launch_home(Some(&entry), Some(&branch), fallback.clone()), branch.0);
        let mut external = entry;
        external.scope = "global".into();
        assert!(!can_resume_in_place(&external, "p-one", "model-a", "https://gateway.test", "key-one"));
        external.scope = "workbench".into();
        external.gateway.clear();
        assert!(!can_resume_in_place(&external, "p-one", "model-a", "https://gateway.test", "key-one"));
    }

    #[test]
    fn new_homes_keep_old_session_configuration_snapshots() {
        let root = PathBuf::from("workbench");
        let workspace = PathBuf::from("project");
        let first = configuration_home(&root, "codex", "p-one", "model-a", "https://gateway.test", &workspace, "key-one");
        assert_eq!(first, configuration_home(&root, "codex", "p-one", "model-a", "https://gateway.test", &workspace, "key-one"));
        assert_ne!(first, configuration_home(&root, "codex", "p-one", "model-b", "https://gateway.test", &workspace, "key-one"));
        assert_ne!(first, configuration_home(&root, "codex", "p-one", "model-a", "https://gateway.test", &workspace, "key-two"));
    }

    #[test]
    fn workspace_scan_excludes_other_project_histories() {
        let root = std::env::temp_dir().join(format!("history-scope-{}", Uuid::new_v4()));
        let selected = root.join("project-a");
        let other = root.join("project-b");
        let home = root.join("workbench/codex/profile");
        fs::create_dir_all(&selected).unwrap();
        fs::create_dir_all(&other).unwrap();
        for (workspace, id) in [(&selected, Uuid::new_v4()), (&other, Uuid::new_v4())] {
            let path = home.join(format!("sessions/2026/11/21/rollout-test-{id}.jsonl"));
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            let rows = [
                json!({"type": "session_meta", "payload": {"id": id.to_string(), "cwd": workspace.display().to_string()}}),
                json!({"type": "response_item", "payload": {"role": "user", "content": "first request"}}),
                json!({"type": "response_item", "payload": {"message": {"role": "user", "content": "latest request"}}}),
            ];
            fs::write(path, rows.iter().map(|value| value.to_string()).collect::<Vec<_>>().join("\n") + "\n").unwrap();
        }
        let rows = scan_workspace(&root.join("workbench"), &selected);
        assert_eq!(rows.len(), 1);
        assert_eq!(PathBuf::from(&rows[0].workspace), selected);
        assert_eq!(rows[0].title, "first request");
        assert_eq!(rows[0].preview, "latest request");
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn archiving_persists_without_changing_transcript_or_resume_identity() {
        let root = std::env::temp_dir().join(format!("history-archive-{}", Uuid::new_v4()));
        let config = root.join("workbench");
        let workspace = root.join("project");
        fs::create_dir_all(&workspace).unwrap();
        let id = Uuid::new_v4().to_string();
        let path = config.join(format!("codex/profile/sessions/2026/11/24/rollout-test-{id}.jsonl"));
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        let transcript = [json!({"type":"session_meta","payload":{"id":id,"cwd":workspace}}),
            json!({"type":"response_item","payload":{"role":"user","content":"archive me"}})]
            .iter().map(|row| row.to_string()).collect::<Vec<_>>().join("\n");
        fs::write(&path, &transcript).unwrap();
        let before = fs::metadata(&path).unwrap().modified().unwrap();
        let row = super::scan_project(&config, &workspace).remove(0);
        assert!(!row.archived);
        super::set_archived(&config, &row.history_ref, &id, "codex", true).unwrap();
        let archived = super::scan_project(&config, &workspace).remove(0);
        assert!(archived.archived);
        assert_eq!(archived.history_ref, row.history_ref);
        assert_eq!(archived.home, row.home);
        assert!(super::set_archived(&config, &row.history_ref, &Uuid::new_v4().to_string(), "codex", false).is_err());
        super::set_archived(&config, &row.history_ref, &id, "codex", false).unwrap();
        assert!(!super::scan_project(&config, &workspace).remove(0).archived);
        assert_eq!(fs::read_to_string(&path).unwrap(), transcript);
        assert_eq!(fs::metadata(&path).unwrap().modified().unwrap(), before);
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn stage_branch_writes_and_reads_fork_lineage_with_legacy_fallback() {
        let root = std::env::temp_dir().join(format!("history-fork-lineage-{}", Uuid::new_v4()));
        let config = root.join("workbench");
        let workspace = root.join("project");
        fs::create_dir_all(&workspace).unwrap();

        let parent_id = Uuid::new_v4().to_string();
        let parent_home = config.join("codex/profile-a");
        let parent_path = parent_home.join(format!("sessions/2026/12/25/rollout-parent-{parent_id}.jsonl"));
        fs::create_dir_all(parent_path.parent().unwrap()).unwrap();
        super::record_profile(&parent_home, "profile-a", "主力中转", "gpt-5.4", "https://a.test/v1", "fp-a").unwrap();
        let transcript = [
            json!({"type": "session_meta", "payload": {"id": parent_id, "cwd": workspace}}),
            json!({"type": "response_item", "payload": {"role": "user", "content": "实现登录认证"}}),
        ]
        .iter()
        .map(|row| row.to_string())
        .collect::<Vec<_>>()
        .join("\n");
        fs::write(&parent_path, &transcript).unwrap();

        let parent = scan_workspace(&config, &workspace).remove(0);
        let (branch_home, _seed) = super::stage_branch(
            &parent,
            &config,
            "profile-b",
            "备用 API",
            "gpt-5.4-mini",
            "https://b.test/v1",
            "fp-b",
        )
        .unwrap();

        // Simulate Codex writing the branched conversation inside the staged branch home.
        let child_id = Uuid::new_v4().to_string();
        let child_path = branch_home.join(format!("sessions/2026/12/25/rollout-child-{child_id}.jsonl"));
        let child_transcript = [
            json!({"type": "session_meta", "payload": {"id": child_id, "cwd": workspace}}),
            json!({"type": "response_item", "payload": {"role": "user", "content": "继续实现刷新令牌"}}),
        ]
        .iter()
        .map(|row| row.to_string())
        .collect::<Vec<_>>()
        .join("\n");
        fs::write(&child_path, &child_transcript).unwrap();

        let rows = scan_workspace(&config, &workspace);
        let forked = rows.iter().find(|r| r.id == child_id).expect("forked row");
        assert_eq!(forked.fork_source_ref.as_deref(), Some(parent.history_ref.as_str()));
        assert_eq!(forked.fork_source_id.as_deref(), Some(parent_id.as_str()));
        assert_eq!(forked.fork_source_title.as_deref(), Some("实现登录认证"));
        assert_eq!(forked.fork_source_profile.as_deref(), Some("主力中转"));
        assert_eq!(forked.fork_source_model.as_deref(), Some("gpt-5.4"));

        // Legacy branch manifest without explicit fork_source_* falls back to imported_sessions[0].
        let legacy_manifest = json!({
            "profile_id": "profile-b",
            "profile_name": "备用 API",
            "model": "gpt-5.4-mini",
            "gateway": "https://b.test/v1",
            "imported_sessions": [parent_id],
        });
        fs::write(branch_home.join("workbench-profile.json"), legacy_manifest.to_string()).unwrap();
        let legacy_rows = scan_workspace(&config, &workspace);
        let legacy_fork = legacy_rows.iter().find(|r| r.id == child_id).expect("legacy fork");
        assert_eq!(legacy_fork.fork_source_id.as_deref(), Some(parent_id.as_str()));
        assert!(legacy_fork.fork_source_ref.is_none());

        let _ = fs::remove_dir_all(root);
    }
}
