//! Local PowerShell handoff. Only a thread UUID and a public binding checksum
//! leave the backend. Resolve the original account locally when the user runs it.
use crate::{
    AppState,
    agy::safe_path,
    history::{self, Conversation},
    official, quote_powershell,
};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    env,
    fs::{self, File, OpenOptions},
    path::{Path, PathBuf},
    process::Command,
    sync::Mutex,
};
use uuid::Uuid;

const CHANGED: &str = "无法确认原会话、项目或调用配置，请返回工作台核对后重新复制。";
const BUSY: &str = "原会话仍在使用或无法确认退出。请先结束本轮并关闭原标签，再执行接续命令。";
const INVALID: &str = "接续命令无效，请从工作台重新复制。";

fn validate_id(id: &str) -> Result<(), String> {
    if !Uuid::parse_str(id).is_ok_and(|u| u.to_string() == id) {
        return Err(INVALID.into());
    }
    Ok(())
}

fn lock_file(root: &Path, id: &str) -> Result<File, String> {
    validate_id(id)?;
    let dir = root.join("resume-locks");
    let path = dir.join(format!("{id}.lock"));
    if !safe_path(root, &path) {
        return Err(BUSY.into());
    }
    fs::create_dir_all(dir).map_err(|_| BUSY)?;
    OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(path)
        .map_err(|_| BUSY.into())
}

// Locks are released by the OS on process exit. A workbench-to-workbench
// handoff can overlap during cleanup. External writers always need exclusivity.
#[derive(Default)]
pub(super) struct Guards(Mutex<HashMap<String, File>>);
impl Guards {
    pub(super) fn hold(&self, root: &Path, id: &str) -> Result<(), String> {
        let mut held = self.0.lock().map_err(|_| BUSY)?;
        if !held.contains_key(id) {
            let file = lock_file(root, id)?;
            file.try_lock_shared()
                .map_err(|_| "此对话正在外部终端运行，请先退出。")?;
            held.insert(id.into(), file);
        }
        Ok(())
    }
}

fn binding(row: &Conversation, cli: &Path) -> String {
    let label = serde_json::json!([
        row.id,
        row.history_ref,
        row.home,
        row.workspace,
        row.scope,
        row.profile_id,
        row.configured_model,
        row.gateway,
        cli
    ]);
    format!("{:x}", Sha256::digest(label.to_string()))
}

fn command(exe: &Path, id: &str, stamp: &str) -> Result<String, String> {
    validate_id(id)?;
    let path = exe.to_str().ok_or(INVALID)?;
    if !exe.is_absolute()
        || path.chars().any(char::is_control)
        || path.contains(['‘', '’', '‚', '‛'])
        || stamp.len() != 64
        || !stamp.bytes().all(|b| b.is_ascii_hexdigit())
    {
        return Err(INVALID.into());
    }
    Ok(format!(
        "Start-Process -FilePath {} -ArgumentList '--resume-codex {id} {stamp}' -NoNewWindow -Wait",
        quote_powershell(path)
    ))
}

fn unique(mut rows: impl Iterator<Item = Conversation>) -> Result<Conversation, String> {
    let row = rows.next().ok_or(CHANGED)?;
    if rows.next().is_some() {
        return Err(CHANGED.into());
    }
    Ok(row)
}

fn for_target(root: &Path, id: &str, home: &Path, workspace: &Path) -> Result<String, String> {
    let row = unique(
        history::resume_candidates(root, id)
            .into_iter()
            .filter(|r| {
                history::same_workspace(&r.home, home)
                    && history::same_workspace(Path::new(&r.workspace), workspace)
            }),
    )?;
    let cli = official::Context::for_home(row.home.clone())?.cli;
    command(
        &env::current_exe().map_err(|_| INVALID)?,
        id,
        &binding(&row, &cli),
    )
}

#[tauri::command(async)]
pub(super) fn codex_resume_command(
    state: tauri::State<'_, AppState>,
    session_id: String,
) -> Result<String, String> {
    let root = state.config_path.parent().ok_or(CHANGED)?;
    let chat = state
        .chats
        .lock()
        .map_err(|_| CHANGED)?
        .get(&session_id)
        .cloned();
    if let Some(chat) = chat {
        let (id, home, workspace) = chat.external_target()?;
        chat.external.hold(root, &id)?;
        return for_target(root, &id, &home, &workspace);
    }
    let handle = state
        .terminals
        .lock()
        .map_err(|_| CHANGED)?
        .get(&session_id)
        .cloned()
        .ok_or(CHANGED)?;
    let watch = handle.conversation.watch.get().ok_or(CHANGED)?;
    let id = watch
        .current_id(&handle)
        .ok_or("未确认当前终端对应的 Codex 会话，请先发送一条消息。")?;
    handle.external.hold(root, &id)?;
    let result = for_target(root, &id, &watch.home, &watch.workspace)?;
    if watch.current_id(&handle).as_ref() != Some(&id) {
        return Err(CHANGED.into());
    }
    Ok(result)
}

fn require_unused(path: &Path) -> Result<(), String> {
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        options.share_mode(0);
    }
    options.open(path).map(|_| ()).map_err(|_| BUSY.into())
}

fn launch(root: &Path, row: &Conversation, ctx: official::Context) -> Result<i32, String> {
    let mut args = Vec::<String>::new();
    let powershell = env::var_os("SystemRoot")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or("找不到 Windows PowerShell。")?
        .join("System32/WindowsPowerShell/v1.0/powershell.exe");
    let mut child = Command::new(powershell);
    if row.scope != "global" {
        child.env_clear().envs(ctx.env.iter().cloned());
        if row.scope == "official" {
            if ctx.home != root.join("codex").join(official::PROFILE)
                || official::Context::new(root)?.status()? != official::Status::SignedIn
            {
                return Err("请在工作台检查官方账号登录状态。".into());
            }
            args.extend(official::FLAGS.iter().map(|s| s.to_string()));
        } else {
            let config = crate::read_config(&root.join("settings.json")).map_err(|_| CHANGED)?;
            let profile = config
                .profiles
                .iter()
                .find(|p| p.id == row.profile_id)
                .ok_or(CHANGED)?;
            let key = crate::key_entry(&profile.id)?
                .get_password()
                .map_err(|_| CHANGED)?;
            let fingerprint = format!("{:x}", Sha256::digest(key.as_bytes()));
            if row.key_fingerprint.is_empty()
                || !history::can_resume_in_place(
                    row,
                    &profile.id,
                    &row.configured_model,
                    &profile.gateway,
                    &fingerprint,
                )
            {
                return Err(CHANGED.into());
            }
            child.env("WORKBENCH_GATEWAY_KEY", key);
        }
    }
    child.env("CODEX_HOME", &row.home);
    args.extend([
        "resume".into(),
        row.id.clone(),
        "--cd".into(),
        row.workspace.clone(),
        "--no-daemon".into(),
    ]);
    if row.scope != "global" {
        if row.scope == "workbench" {
            args.extend(["--model".into(), row.configured_model.clone()]);
        }
        args.extend(crate::AgentPermission::Restricted.args("codex"));
        args.extend(crate::tools::apply(
            &root.join("tools/codex"),
            &row.home,
            "codex",
        )?);
    }
    let exe = ctx.cli.to_str().ok_or(CHANGED)?;
    if std::iter::once(exe)
        .chain(args.iter().map(String::as_str))
        .any(|arg| arg.contains(['‘', '’', '‚', '‛']) || arg.chars().any(char::is_control))
    {
        return Err("项目路径或启动选项包含 PowerShell 不支持的字符。".into());
    }
    let cli = quote_powershell(exe);
    let options = args
        .iter()
        .map(|a| quote_powershell(a))
        .collect::<Vec<_>>()
        .join(" ");
    require_unused(&row.source)?;
    let status = child
        .current_dir(&row.workspace)
        .args(["-NoLogo", "-NoProfile", "-Command"])
        .arg(format!("& {cli} {options}; exit $LASTEXITCODE"))
        .status()
        .map_err(|_| "无法在当前 PowerShell 启动 Codex。")?;
    Ok(status.code().unwrap_or(1))
}

pub fn run() -> Result<i32, String> {
    let args = env::args_os().skip(2).collect::<Vec<_>>();
    let [id, stamp] = args.as_slice() else {
        return Err(INVALID.into());
    };
    let id = id.to_str().ok_or(INVALID)?;
    let stamp = stamp.to_str().ok_or(INVALID)?;
    validate_id(id)?;
    let root = env::var_os("APPDATA")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or(CHANGED)?
        .join("com.cassette.agentworkbench");
    let guard = lock_file(&root, id)?;
    guard.try_lock().map_err(|_| BUSY)?;
    let rows = history::resume_candidates(&root, id);
    let row = unique(rows.into_iter().filter(|r| {
        official::Context::for_home(r.home.clone()).is_ok_and(|ctx| binding(r, &ctx.cli) == stamp)
    }))?;
    let context = official::Context::for_home(row.home.clone())?;
    if binding(&row, &context.cli) != stamp || !Path::new(&row.workspace).is_dir() {
        return Err(CHANGED.into());
    }
    require_unused(&row.source)?;
    launch(&root, &row, context)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn clipboard_contains_only_the_quoted_launcher_uuid_and_binding() {
        let id = Uuid::new_v4().to_string();
        let exe = env::temp_dir().join("Work's bench.exe");
        let stamp = "a".repeat(64);
        let text = command(&exe, &id, &stamp).unwrap();
        assert!(text.contains("Work''s bench.exe' -ArgumentList '--resume-codex "));
        assert!(text.ends_with(&format!("{id} {stamp}' -NoNewWindow -Wait")));
        assert!(command(&exe, "--last", &stamp).is_err());
        assert!(command(&exe, &id, "bad' command").is_err());
        assert!(command(&env::temp_dir().join("bad\npath"), &id, &stamp).is_err());
        assert!(command(&env::temp_dir().join("bad’path"), &id, &stamp).is_err());
    }

    #[test]
    fn both_sides_respect_a_single_external_owner() {
        let root = env::temp_dir().join(Uuid::new_v4().to_string());
        let id = Uuid::new_v4().to_string();
        let workbench = Guards::default();
        workbench.hold(&root, &id).unwrap();
        workbench.hold(&root, &id).unwrap();
        let external = lock_file(&root, &id).unwrap();
        assert!(external.try_lock().is_err());
        drop(workbench);
        external.try_lock().unwrap();
        assert!(Guards::default().hold(&root, &id).is_err());
        assert!(lock_file(&root, &id).unwrap().try_lock().is_err());
        assert!(lock_file(&root, "../../not-an-id").is_err());
        drop(external);
        Guards::default().hold(&root, &id).unwrap();
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn exact_scoped_history_only_never_use_latest_or_another_gateway() {
        let root = env::temp_dir().join(Uuid::new_v4().to_string());
        let id = Uuid::new_v4().to_string();
        let cli = root.join("codex.exe");
        for name in ["a", "b"] {
            let home = root.join("codex").join(name);
            let sessions = home.join("sessions/2026/01/13");
            fs::create_dir_all(&sessions).unwrap();
            history::record_profile(
                &home,
                "profile",
                "test",
                "model-x",
                "https://example.invalid",
                "fake-fingerprint",
            )
            .unwrap();
            let header = serde_json::json!({"type":"session_meta","payload":{"id":id,"cwd":root}});
            let turn = serde_json::json!({"type":"event_msg","payload":{"type":"user_message","message":"hello"}});
            fs::write(
                sessions.join(format!("rollout-2026-{id}.jsonl")),
                format!("{header}\n{turn}\n"),
            )
            .unwrap();
        }
        let rows = history::resume_candidates(&root, &id);
        assert_eq!(rows.len(), 2);
        assert_ne!(binding(&rows[0], &cli), binding(&rows[1], &cli));
        assert!(unique(rows.into_iter()).is_err());
        let mut row = history::resume_candidates(&root, &id).remove(0);
        let stamp = binding(&row, &cli);
        assert_ne!(stamp, binding(&row, &root.join("other.exe")));
        let text = command(&cli, &id, &stamp).unwrap();
        for private in [
            "profile",
            "example.invalid",
            "fake-fingerprint",
            "model-x",
            "hello",
        ] {
            assert!(!text.contains(private));
        }
        row.gateway = "https://other.invalid".into();
        assert_ne!(stamp, binding(&row, &cli));
        fs::remove_dir_all(root).unwrap();
    }
}
