//! Isolated Antigravity CLI launches and the native summary / trajectory databases.
use crate::{
    AgentPermission, KeyProfile, StartTerminalRequest, TerminalInfo,
    history::{self, Conversation},
    quote_powershell,
};
use portable_pty::CommandBuilder;
use reqwest::Url;
use rusqlite::{Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    env, fs,
    io::Write,
    path::{Path, PathBuf},
    time::Duration,
};
use uuid::Uuid;

const DATA: &str = ".gemini/antigravity-cli";
const PROJECT: &str = ".gemini/config/projects/default-cli-project.json";

#[derive(Serialize, Deserialize)]
struct Origin {
    profile_id: String,
    profile_name: String,
    gateway: String,
    protocol: String,
    model: String,
    workspace: PathBuf,
    key_fingerprint: String,
}

impl Origin {
    fn scope(&self) -> String {
        let identity = serde_json::json!([
            self.profile_id,
            self.gateway,
            self.protocol,
            self.model,
            self.workspace,
            self.key_fingerprint
        ]);
        let hash = format!("{:x}", Sha256::digest(identity.to_string().as_bytes()));
        format!("scope-{}", &hash[..24])
    }

    fn load(home: &Path) -> Option<Self> {
        let manifest = home.join("workbench-profile.json");
        if !safe_path(home, &manifest) {
            return None;
        }
        let origin: Self = serde_json::from_slice(&fs::read(manifest).ok()?).ok()?;
        (origin.workspace.is_absolute()
            && matches!(origin.protocol.as_str(), "openai" | "genai")
            && home.file_name()?.to_str()? == origin.scope())
        .then_some(origin)
    }
}

// Reject directory junctions as well as symlinks in workbench-managed paths.
pub(super) fn safe_path(home: &Path, path: &Path) -> bool {
    if !path.starts_with(home) {
        return false;
    }
    for part in path.ancestors() {
        match fs::symlink_metadata(part) {
            Ok(meta) => {
                if meta.is_symlink() {
                    return false;
                }
                #[cfg(windows)]
                {
                    use std::os::windows::fs::MetadataExt;
                    if meta.file_attributes() & 0x400 != 0 {
                        return false;
                    }
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => return false,
        }
        if part == home {
            return true;
        }
    }
    false
}

fn ensure_file(home: &Path, path: &Path, data: &[u8]) -> Result<(), String> {
    if !safe_path(home, path) {
        return Err("Antigravity 私有配置路径无效".into());
    }
    if path.is_file() {
        return Ok(());
    }
    fs::create_dir_all(path.parent().ok_or("Antigravity 配置目录无效")?)
        .map_err(|_| "无法创建 Antigravity 私有目录")?;
    match fs::File::create_new(path) {
        Ok(mut file) => file
            .write_all(data)
            .map_err(|_| "保存 Antigravity 配置失败".into()),
        Err(e)
            if e.kind() == std::io::ErrorKind::AlreadyExists
                && path.is_file()
                && safe_path(home, path) =>
        {
            Ok(())
        }
        Err(_) => Err("创建 Antigravity 配置失败".into()),
    }
}

fn gateway_base(gateway: &str, protocol: &str) -> Result<String, String> {
    let suffix = match protocol {
        "openai" => "v1",
        "genai" => "v1beta",
        _ => return Err("请选择有效的 Antigravity 网关协议".into()),
    };
    crate::normalize_gateway(gateway)?;
    let base = gateway.trim_end_matches('/');
    let url = Url::parse(base).map_err(|_| "网关地址无效")?;
    Ok(if url.path().trim_matches('/').is_empty() {
        format!("{base}/{suffix}")
    } else {
        base.into()
    })
}

fn installed_cli() -> Result<PathBuf, String> {
    let mut dirs: Vec<_> = env::split_paths(&env::var_os("PATH").unwrap_or_default()).collect();
    if let Some(user) = env::var_os("USERPROFILE") {
        dirs.push(PathBuf::from(user).join(".local/bin"));
    }
    find_cli(dirs)
}

fn find_cli(dirs: impl IntoIterator<Item = PathBuf>) -> Result<PathBuf, String> {
    let dirs: Vec<_> = dirs.into_iter().filter(|p| p.is_absolute()).collect();
    for dir in &dirs {
        for name in ["agy.exe", "agy.cmd", "agy.ps1"] {
            let path = dir.join(name);
            if path.is_file() {
                return Ok(path);
            }
        }
    }
    Err(
        "找不到 agy.exe、agy.cmd 或 agy.ps1，请先安装 Antigravity CLI 并将其添加到 PATH，然后重启工作台。"
            .into(),
    )
}

pub(super) fn prepare(
    root: &Path,
    workspace: &Path,
    request: &StartTerminalRequest,
    profile: &KeyProfile,
    key: &str,
    source: Option<&Conversation>,
    fork: bool,
) -> Result<(CommandBuilder, String, TerminalInfo), String> {
    prepare_with_cli(
        root,
        workspace,
        request,
        profile,
        key,
        source,
        fork,
        &installed_cli()?,
    )
}

fn prepare_with_cli(
    root: &Path,
    workspace: &Path,
    request: &StartTerminalRequest,
    profile: &KeyProfile,
    key: &str,
    source: Option<&Conversation>,
    fork: bool,
    executable: &Path,
) -> Result<(CommandBuilder, String, TerminalInfo), String> {
    let protocol = request.agy_protocol.as_deref().unwrap_or("openai");
    let base = gateway_base(&profile.gateway, protocol)?;
    let model = if protocol == "genai" {
        request
            .model
            .strip_prefix("models/")
            .unwrap_or(&request.model)
    } else {
        &request.model
    };
    if model.trim().is_empty() || model.starts_with('-') || model.chars().any(char::is_control) {
        return Err("Antigravity 模型 ID 无效".into());
    }
    if matches!(request.permission_mode, AgentPermission::Full) {
        return Err("请确认 Antigravity 的权限设置".into());
    }
    if request.session_mode == "resume" && source.is_none() {
        return Err("请先选择要恢复的 Antigravity 对话".into());
    }
    let origin = Origin {
        profile_id: profile.id.clone(),
        profile_name: profile.name.clone(),
        gateway: profile.gateway.clone(),
        protocol: protocol.into(),
        model: request.model.clone(),
        workspace: workspace.into(),
        key_fingerprint: format!("{:x}", Sha256::digest(key.as_bytes())),
    };
    let home = if let Some(entry) = source.filter(|_| !fork) {
        entry.home.clone()
    } else {
        root.join("agy").join(origin.scope())
    };
    if !safe_path(root, &home.join(DATA)) || !safe_path(root, &home.join(".gemini/config")) {
        return Err("Antigravity 私有目录无效".into());
    }
    ensure_file(
        &home,
        &home.join("workbench-profile.json"),
        &serde_json::to_vec(&origin).map_err(|e| e.to_string())?,
    )?;
    let saved = Origin::load(&home).ok_or("无法确认 Antigravity 会话配置，请刷新后重试")?;
    if saved.profile_id != profile.id
        || saved.gateway != profile.gateway
        || saved.model != request.model
        || saved.protocol != protocol
        || saved.key_fingerprint != origin.key_fingerprint
        || !history::same_workspace(&saved.workspace, workspace)
    {
        return Err("原 Antigravity 配置与当前选择不匹配".into());
    }
    ensure_file(
        &home,
        &home.join(PROJECT),
        br#"{"id":"default-cli-project","name":"CLI Project","projectResources":{}}"#,
    )?;
    // Validate tools before making a branch. System CLI launches never go through here.
    crate::tools::apply(&root.join("tools/agy"), &home, "agy")?;
    let mut shell = CommandBuilder::new("powershell.exe");
    shell.env_clear();
    for name in [
        "SystemRoot",
        "WINDIR",
        "COMSPEC",
        "PATHEXT",
        "PATH",
        "TEMP",
        "TMP",
        "ProgramFiles",
        "ProgramFiles(x86)",
        "ProgramData",
        "PROCESSOR_ARCHITECTURE",
        "USERNAME",
        "LANG",
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "ALL_PROXY",
        "NO_PROXY",
    ] {
        if let Some(value) = env::var_os(name) {
            shell.env(name, value);
        }
    }
    shell.env("HOME", &home);
    shell.env("USERPROFILE", &home);
    for (name, dir) in [
        ("APPDATA", "AppData/Roaming"),
        ("LOCALAPPDATA", "AppData/Local"),
    ] {
        let path = home.join(dir);
        if !safe_path(&home, &path) {
            return Err("Antigravity 应用数据目录无效".into());
        }
        fs::create_dir_all(&path).map_err(|_| "无法创建 Antigravity 应用数据目录")?;
        shell.env(name, path);
    }
    shell.env(
        "NO_PROXY",
        crate::local_network_bypass(env::var("NO_PROXY").ok().as_deref(), None),
    );
    shell.env("AGY_LLM_GATEWAY_URL", base);
    shell.env("AGY_LLM_GATEWAY_WIRE_PROTOCOL", protocol);
    shell.env("AGY_LLM_GATEWAY_MODELS", model);
    shell.env("AGY_LLM_GATEWAY_API_KEY", key);
    shell.cwd(workspace);
    let mut args = vec!["--model".to_string(), model.into()];
    args.extend(request.permission_mode.args("agy"));
    args.extend(crate::reasoning::args(
        "agy",
        request.reasoning_effort.as_deref(),
    )?);
    if let Some(entry) = source {
        let id = if fork {
            fork_conversation(entry, &home)?
        } else {
            entry.id.clone()
        };
        args.extend(["--conversation".into(), id]);
    } else if request.session_mode == "continue" {
        args.push("--continue".into());
    }
    let command = format!(
        "& {} {}",
        quote_powershell(&executable.to_string_lossy()),
        args.iter()
            .map(|arg| quote_powershell(arg))
            .collect::<Vec<_>>()
            .join(" ")
    );
    let info = TerminalInfo {
        chat: false,
        id: Uuid::new_v4().to_string(),
        title: format!("Antigravity · {}", request.model),
        workspace: workspace.display().to_string(),
        client: "agy".into(),
        model: request.model.clone(),
        scope: "workbench".into(),
        history_ref: source
            .filter(|_| !fork)
            .map(|entry| entry.history_ref.clone()),
    };
    Ok((shell, command, info))
}

pub(super) fn scan_workbench(root: &Path, workspace: Option<&Path>, rows: &mut Vec<Conversation>) {
    let folder = root.join("agy");
    if !safe_path(root, &folder) {
        return;
    }
    let Ok(entries) = folder.read_dir() else {
        return;
    };
    for entry in entries.flatten() {
        let home = entry.path();
        if let Some(origin) = Origin::load(&home) {
            if workspace.is_some_and(|target| !history::same_workspace(&origin.workspace, target)) {
                continue;
            }
            let _ = read_home(&home, Some(&origin), workspace, rows);
        }
    }
}

pub(super) fn scan_system(home: &Path, workspace: Option<&Path>, rows: &mut Vec<Conversation>) {
    let _ = read_home(home, None, workspace, rows);
}

fn readonly(path: &Path) -> rusqlite::Result<Connection> {
    let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    db.busy_timeout(Duration::from_millis(250))?;
    db.execute_batch("PRAGMA trusted_schema=OFF; PRAGMA query_only=ON;")?;
    Ok(db)
}

fn workspace_path(uris: &str) -> Option<PathBuf> {
    let values: Vec<serde_json::Value> = serde_json::from_str(uris).ok()?;
    values.iter().find_map(|uri| {
        let url = Url::parse(uri.as_str()?).ok()?;
        if url.scheme() != "file" || !matches!(url.host_str(), None | Some("localhost")) {
            return None;
        }
        url.to_file_path().ok().filter(|path| path.is_absolute())
    })
}

fn read_home(
    home: &Path,
    origin: Option<&Origin>,
    workspace: Option<&Path>,
    rows: &mut Vec<Conversation>,
) -> rusqlite::Result<()> {
    let data = home.join(DATA);
    let db_path = data.join("conversation_summaries.db");
    if !safe_path(home, &db_path) || !db_path.is_file() {
        return Ok(());
    }
    let db = readonly(&db_path)?;
    let mut stmt = db.prepare(
        "SELECT conversation_id, substr(coalesce(title,''),1,180),
        substr(coalesce(preview,''),1,180), cast(coalesce(workspace_uris,'[]') as text),
        coalesce(cast(strftime('%s',last_modified_time) as integer),0), coalesce(status,''),
        coalesce(not_fully_idle,1) FROM conversation_summaries ORDER BY last_modified_time DESC",
    )?;
    let mut records = stmt.query([])?;
    let mut count = 0;
    while let Some(record) = records.next()? {
        let Ok(id) = record.get::<_, String>(0) else {
            continue;
        };
        if !Uuid::parse_str(&id).is_ok_and(|uuid| uuid.to_string() == id) {
            continue;
        }
        let source = data.join("conversations").join(format!("{id}.db"));
        if !safe_path(home, &source) || !source.is_file() {
            continue;
        }
        let directory = origin
            .map(|o| o.workspace.clone())
            .or_else(|| workspace_path(&record.get::<_, String>(3).ok()?));
        let Some(directory) = directory else {
            continue;
        };
        if workspace.is_some_and(|target| !history::same_workspace(target, &directory)) {
            continue;
        }
        let title = record.get::<_, String>(1).unwrap_or_default();
        let preview = record.get::<_, String>(2).unwrap_or_default();
        let idle = record
            .get::<_, String>(5)
            .is_ok_and(|state| state.ends_with("_IDLE"))
            && record.get::<_, bool>(6).is_ok_and(|busy| !busy);
        let digest = Sha256::digest(format!("agy\0{}", source.display()).as_bytes());
        rows.push(Conversation {
            id,
            history_ref: format!("{digest:x}")[..16].into(),
            client: "agy".into(),
            title: if title.trim().is_empty() {
                if preview.is_empty() {
                    "Antigravity".into()
                } else {
                    preview.clone()
                }
            } else {
                title
            },
            preview,
            workspace: directory.display().to_string(),
            model: origin.map(|o| o.model.clone()).unwrap_or_default(),
            configured_model: origin.map(|o| o.model.clone()).unwrap_or_default(),
            profile_id: origin
                .map(|o| o.profile_id.clone())
                .unwrap_or_else(|| "global".into()),
            profile_name: origin
                .map(|o| o.profile_name.clone())
                .unwrap_or_else(|| "系统 CLI".into()),
            gateway: origin.map(|o| o.gateway.clone()).unwrap_or_default(),
            key_fingerprint: origin
                .map(|o| o.key_fingerprint.clone())
                .unwrap_or_default(),
            agy_protocol: origin.map(|o| o.protocol.clone()),
            agy_idle: Some(idle),
            updated_at: record.get(4).unwrap_or_default(),
            scope: if origin.is_some() {
                "workbench"
            } else {
                "global"
            }
            .into(),
            archived: false,
            project_id: None,
            project_path: None,
            custom_title: false,
            home: home.into(),
            source,
        });
        count += 1;
        if count >= 1000 {
            break;
        }
    }
    Ok(())
}

fn fork_conversation(source: &Conversation, home: &Path) -> Result<String, String> {
    if source.agy_idle != Some(true) {
        return Err("原 Antigravity 对话仍在运行，请等本轮结束再创建分支。".into());
    }
    let folder = home.join(DATA).join("conversations");
    if !safe_path(&source.home, &source.source) || !safe_path(home, &folder) {
        return Err("Antigravity 会话路径无效".into());
    }
    fs::create_dir_all(&folder).map_err(|_| "无法创建 Antigravity 分支目录")?;
    let id = Uuid::new_v4().to_string();
    let temp = folder.join(format!(".{id}.tmp"));
    let destination = folder.join(format!("{id}.db"));
    fs::File::create_new(&temp).map_err(|_| "无法创建 Antigravity 临时文件")?;
    let result = (|| -> rusqlite::Result<()> {
        let original = readonly(&source.source)?;
        let mut snapshot = Connection::open_with_flags(&temp, OpenFlags::SQLITE_OPEN_READ_WRITE)?;
        snapshot.execute_batch("PRAGMA trusted_schema=OFF;")?;
        {
            let backup = rusqlite::backup::Backup::new(&original, &mut snapshot)?;
            if !matches!(backup.step(-1)?, rusqlite::backup::StepResult::Done) {
                return Err(rusqlite::Error::InvalidQuery);
            }
        }
        snapshot.execute_batch("PRAGMA journal_mode=DELETE;")?;
        // Keep trajectory and step IDs intact. Only the containing conversation changes owner.
        if snapshot.execute(
            "UPDATE trajectory_meta SET cascade_id=?1 WHERE cascade_id=?2",
            [&id, &source.id],
        )? != 1
        {
            return Err(rusqlite::Error::InvalidQuery);
        }
        Ok(())
    })();
    let published = result.is_ok() && fs::hard_link(&temp, &destination).is_ok();
    let _ = fs::remove_file(temp);
    if !published {
        return Err("无法复制 Antigravity 对话，请确认原会话已空闲且存储格式受支持。".into());
    }
    Ok(id)
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Fixture(PathBuf);

    impl Fixture {
        fn new() -> Self {
            let root = env::temp_dir().join(format!("workbench-agy-{}", Uuid::new_v4()));
            fs::create_dir_all(root.join("研究 项目")).unwrap();
            Self(root)
        }

        fn request(&self) -> StartTerminalRequest {
            StartTerminalRequest {
                chat: false,
                profile_id: "p1".into(),
                client: "agy".into(),
                model: "models/test".into(),
                workspace: self.0.join("研究 项目").display().to_string(),
                session_mode: "new".into(),
                history_ref: None,
                history_id: None,
                confirmed_gateway: None,
                history_action: None,
                permission_mode: AgentPermission::Restricted,
                reasoning_effort: Some("high".into()),
                agy_protocol: Some("genai".into()),
            }
        }

        fn launch(
            &self,
            request: &StartTerminalRequest,
            source: Option<&Conversation>,
            fork: bool,
        ) -> (CommandBuilder, String, TerminalInfo) {
            let profile = KeyProfile {
                id: request.profile_id.clone(),
                name: "测试".into(),
                gateway: "https://gateway.test".into(),
                model_catalog_url: String::new(),
            };
            prepare_with_cli(
                &self.0,
                Path::new(&request.workspace),
                request,
                &profile,
                "dummy-key",
                source,
                fork,
                Path::new("CLI's folder/agy.exe"),
            )
            .unwrap()
        }

        fn seed(&self, home: &Path, workspace: &Path) -> String {
            let id = Uuid::new_v4().to_string();
            let data = home.join(DATA);
            fs::create_dir_all(data.join("conversations")).unwrap();
            let summary = Connection::open(data.join("conversation_summaries.db")).unwrap();
            summary
                .execute_batch(
                    "CREATE TABLE conversation_summaries (conversation_id, title, preview,
                workspace_uris, last_modified_time, status, not_fully_idle)",
                )
                .unwrap();
            let uris = serde_json::json!([Url::from_directory_path(workspace).unwrap().as_str()])
                .to_string();
            summary
                .execute(
                    "INSERT INTO conversation_summaries VALUES (?1,'研究','预览',?2,
                '2026-12-12 12:00:00','CASCADE_STATUS_IDLE',0)",
                    [&id, &uris],
                )
                .unwrap();
            let conversation =
                Connection::open(data.join("conversations").join(format!("{id}.db"))).unwrap();
            conversation
                .execute_batch("CREATE TABLE trajectory_meta(cascade_id,step)")
                .unwrap();
            conversation
                .execute(
                    "INSERT INTO trajectory_meta VALUES (?1, 'preserved')",
                    [&id],
                )
                .unwrap();
            id
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn gateway_settings_are_scoped_and_not_in_command_or_manifest() {
        let f = Fixture::new();
        let mut request = f.request();
        let (shell, command, _) = f.launch(&request, None, false);
        let home = PathBuf::from(shell.get_env("USERPROFILE").unwrap());
        assert_eq!(shell.get_env("HOME"), Some(home.as_os_str()));
        assert!(home.starts_with(f.0.join("agy")));
        assert!(home.join(PROJECT).is_file());
        assert_eq!(
            shell.get_env("AGY_LLM_GATEWAY_URL").unwrap(),
            "https://gateway.test/v1beta"
        );
        assert_eq!(shell.get_env("AGY_LLM_GATEWAY_MODELS").unwrap(), "test");
        assert_eq!(
            shell.get_env("AGY_LLM_GATEWAY_API_KEY").unwrap(),
            "dummy-key"
        );
        assert!(
            command.contains("CLI''s folder/agy.exe")
                && command.contains("'--sandbox'")
                && command.contains("'--effort' 'high'")
        );
        assert!(!command.contains("dummy-key"));
        let manifest = fs::read_to_string(home.join("workbench-profile.json")).unwrap();
        assert!(!manifest.contains("dummy-key"));
        request.agy_protocol = None;
        let (openai, _, _) = f.launch(&request, None, false);
        assert_ne!(openai.get_env("HOME"), shell.get_env("HOME"));
        assert_eq!(
            openai.get_env("AGY_LLM_GATEWAY_MODELS").unwrap(),
            "models/test"
        );
        assert_eq!(
            openai.get_env("AGY_LLM_GATEWAY_URL").unwrap(),
            "https://gateway.test/v1"
        );
        assert_eq!(
            gateway_base("https://gateway.test/prefix", "genai").unwrap(),
            "https://gateway.test/prefix"
        );
        assert!(gateway_base("https://gateway.test", "other").is_err());
    }

    #[test]
    fn cli_resolution_supports_windows_npm_command_shims() {
        let f = Fixture::new();
        let first = f.0.join("first");
        let second = f.0.join("second");
        fs::create_dir_all(&first).unwrap();
        fs::create_dir_all(&second).unwrap();
        fs::write(first.join("agy.cmd"), b"shim").unwrap();
        fs::write(second.join("agy.exe"), b"executable").unwrap();
        assert_eq!(
            find_cli([first.clone(), second.clone()]).unwrap(),
            first.join("agy.cmd")
        );
        fs::write(first.join("agy.exe"), b"local executable").unwrap();
        assert_eq!(
            find_cli([first.clone(), second]).unwrap(),
            first.join("agy.exe")
        );
        assert!(find_cli([PathBuf::from("relative")]).is_err());
    }

    #[test]
    fn tools_follow_private_launch_resume_and_branch_only() {
        let f = Fixture::new();
        let mut request = f.request();
        let root = f.0.join("tools/agy");
        fs::create_dir_all(&root).unwrap();
        let settings = root.join("tools.json");
        fs::write(&settings, r#"{"screen":true}"#).unwrap();
        let (shell, _, _) = f.launch(&request, None, false);
        let home = PathBuf::from(shell.get_env("HOME").unwrap());
        let path = home.join(".gemini/config/mcp_config.json");
        let read = |path: &Path| {
            serde_json::from_slice::<serde_json::Value>(&fs::read(path).unwrap()).unwrap()
        };
        assert_eq!(
            read(&path)["mcpServers"]["workbench_screen"]["args"][0],
            "--screen-mcp"
        );
        let workspace = PathBuf::from(&request.workspace);
        f.seed(&home, &workspace);
        let row = history::scan_workspace(&f.0, &workspace).pop().unwrap();
        request.session_mode = "resume".into();
        fs::write(&settings, "{}").unwrap();
        f.launch(&request, Some(&row), false);
        assert_eq!(read(&path)["mcpServers"], serde_json::json!({}));
        fs::write(&settings, r#"{"screen":true}"#).unwrap();
        request.profile_id = "p2".into();
        let (branch, cmd, _) = f.launch(&request, Some(&row), true);
        let target = PathBuf::from(branch.get_env("HOME").unwrap());
        assert_ne!(target, home);
        assert_eq!(
            read(&target.join(".gemini/config/mcp_config.json"))["mcpServers"]["workbench_screen"]
                ["args"][0],
            "--screen-mcp"
        );
        assert!(read(&path)["mcpServers"].get("workbench_screen").is_none());
        assert!(!cmd.contains("--screen-mcp") && !cmd.contains("dummy-key"));
    }

    #[test]
    fn native_history_keeps_scope_and_id_and_forks_only_when_idle() {
        let f = Fixture::new();
        let mut request = f.request();
        let (shell, _, _) = f.launch(&request, None, false);
        let home = PathBuf::from(shell.get_env("HOME").unwrap());
        let workspace = PathBuf::from(&request.workspace);
        let id = f.seed(&home, &workspace);
        let mut row = history::scan_workspace(&f.0, &workspace).pop().unwrap();
        assert!(history::scan_workspace(&f.0, &f.0).is_empty());
        assert_eq!(row.id, id);
        assert_eq!(row.agy_protocol.as_deref(), Some("genai"));
        assert_eq!(row.agy_idle, Some(true));
        assert_eq!(row.model, "models/test");
        let public = serde_json::to_value(&row).unwrap();
        assert!(public.get("key_fingerprint").is_none() && public.get("source").is_none());
        request.session_mode = "resume".into();
        let (_, cmd, info) = f.launch(&request, Some(&row), false);
        assert!(cmd.contains(&id));
        assert_eq!(info.history_ref.as_ref(), Some(&row.history_ref));
        let original = fs::read(&row.source).unwrap();
        request.profile_id = "p2".into();
        let (branch, cmd, info) = f.launch(&request, Some(&row), true);
        assert!(info.history_ref.is_none());
        assert!(!cmd.contains(&id));
        let target = PathBuf::from(branch.get_env("HOME").unwrap());
        assert_ne!(target, home);
        let folder = target.join(DATA).join("conversations");
        let copy = fs::read_dir(&folder)
            .unwrap()
            .next()
            .unwrap()
            .unwrap()
            .path();
        let new_id = copy.file_stem().unwrap().to_str().unwrap();
        assert!(cmd.contains(new_id));
        let result: (String, String) = readonly(&copy)
            .unwrap()
            .query_row("SELECT cascade_id,step FROM trajectory_meta", [], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .unwrap();
        assert_eq!(result, (new_id.to_owned(), "preserved".into()));
        row.agy_idle = Some(false);
        assert!(fork_conversation(&row, &target).is_err());
        assert_eq!(fs::read_dir(folder).unwrap().count(), 1);
        assert_eq!(fs::read(row.source).unwrap(), original);
    }

    #[test]
    fn system_history_decodes_local_project_uris_and_rejects_mismatched_trajectory() {
        let f = Fixture::new();
        let workspace = f.0.join("研究 项目");
        let id = f.seed(&f.0, &workspace);
        let mut rows = Vec::new();
        scan_system(&f.0, Some(&f.0), &mut rows);
        assert!(rows.is_empty());
        scan_system(&f.0, Some(&workspace), &mut rows);
        let row = rows.pop().unwrap();
        assert_eq!(row.scope, "global");
        assert_eq!(row.id, id);
        assert!(row.agy_protocol.is_none());
        Connection::open(&row.source)
            .unwrap()
            .execute("UPDATE trajectory_meta SET cascade_id='other'", [])
            .unwrap();
        let target = f.0.join("isolated");
        assert!(fork_conversation(&row, &target).is_err());
        assert_eq!(
            fs::read_dir(target.join(DATA).join("conversations"))
                .unwrap()
                .count(),
            0
        );
    }
}
