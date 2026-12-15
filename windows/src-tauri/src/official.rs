//! A single workbench-owned ChatGPT profile. Login is a desktop-only child,
//! never a workbench terminal. Its console is independent from SSH and replay.
use super::{
    AppState, StartTerminalRequest, TerminalInfo, agy::safe_path, history::Conversation,
    launch_terminal, live_session::Watch, local_network_bypass, quote_powershell, reasoning, tools,
};
use portable_pty::CommandBuilder;
use serde::{Deserialize, Serialize};
use std::{
    env,
    ffi::OsString,
    fs,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::Mutex,
    time::{Duration, Instant},
};
use tauri::Manager;

pub(super) const PROFILE: &str = "official-codex";
// Serializes mutation with the status preflight through PTY registration.
static ACCOUNT: Mutex<()> = Mutex::new(());
const BUSY: &str = "正在检查或更改 Codex 官方账号，请稍后重试";
const UNKNOWN: &str = "无法确认工作台的 ChatGPT 登录状态，请在电脑上选择「官方账号」检查 Codex CLI";
const LOGIN_REQUIRED: &str = "请在电脑上选择 Codex「官方账号」，先登录 ChatGPT";
pub(super) const FLAGS: &[&str] = &[
    "-c",
    "cli_auth_credentials_store=file",
    "-c",
    "forced_login_method=chatgpt",
    "-c",
    "model_provider=openai",
];

#[derive(Deserialize, PartialEq, Eq, Copy, Clone)]
#[serde(rename_all = "lowercase")]
pub(super) enum Action {
    Status,
    Login,
    Logout,
}
#[derive(Serialize, PartialEq, Eq, Debug)]
#[serde(rename_all = "camelCase")]
pub(super) enum Status {
    SignedIn,
    SignedOut,
}

fn private_home(root: &Path) -> Result<PathBuf, String> {
    let home = root.join("codex").join(PROFILE);
    for name in [
        "config.toml",
        "auth.json",
        "sessions",
        "skills",
        "workbench-profile.json",
    ] {
        if !safe_path(root, &home.join(name)) {
            return Err("官方账号私有目录含链接或无法访问，已停止。".into());
        }
    }
    fs::create_dir_all(&home).map_err(|_| "无法创建官方账号目录")?;
    // Never inspect auth.json. Native Codex owns it and the sign-in lifecycle.
    let path = home.join("config.toml");
    match fs::File::create_new(&path) {
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists && path.is_file() => {}
        Err(_) => return Err("无法创建官方账号配置".into()),
    }
    Ok(home)
}

fn cli_path(dirs: impl IntoIterator<Item = PathBuf>) -> Result<PathBuf, String> {
    for dir in dirs.into_iter().filter(|d| d.is_absolute()) {
        for name in ["codex.exe", "codex.cmd", "codex.ps1"] {
            let path = dir.join(name);
            if path.is_file() {
                return Ok(path);
            }
        }
    }
    Err("找不到 Codex CLI，请先安装并将其添加到 PATH。".into())
}

pub(super) struct Context {
    pub(super) home: PathBuf,
    pub(super) cli: PathBuf,
    pub(super) env: Vec<(&'static str, OsString)>,
}

impl Context {
    pub(super) fn new(root: &Path) -> Result<Self, String> {
        Self::for_home(private_home(root)?)
    }
    pub(super) fn for_home(home: PathBuf) -> Result<Self, String> {
        let mut dirs: Vec<_> = env::split_paths(&env::var_os("PATH").unwrap_or_default())
            .filter(|p| p.is_absolute())
            .collect();
        if let Some(user) = env::var_os("USERPROFILE") {
            dirs.push(PathBuf::from(user).join(".local/bin"));
        }
        if let Some(appdata) = env::var_os("APPDATA") {
            dirs.push(PathBuf::from(appdata).join("npm"));
        }
        let cli = cli_path(dirs.iter().cloned())?;
        let mut env: Vec<_> = [
            "SystemRoot",
            "WINDIR",
            "COMSPEC",
            "PATHEXT",
            "USERPROFILE",
            "HOME",
            "APPDATA",
            "LOCALAPPDATA",
            "TEMP",
            "TMP",
            "ProgramFiles",
            "ProgramFiles(x86)",
            "ProgramData",
            "PROCESSOR_ARCHITECTURE",
            "USERNAME",
            "USERDOMAIN",
            "HOMEDRIVE",
            "HOMEPATH",
            "LANG",
            "HTTP_PROXY",
            "HTTPS_PROXY",
            "ALL_PROXY",
            "SSL_CERT_FILE",
            "SSL_CERT_DIR",
        ]
        .into_iter()
        .filter_map(|k| env::var_os(k).map(|v| (k, v)))
        .collect();
        env.push(("CODEX_HOME", home.as_os_str().to_owned()));
        env.push((
            "PATH",
            env::join_paths(dirs).map_err(|_| "无法读取系统 PATH")?,
        ));
        env.push((
            "NO_PROXY",
            local_network_bypass(env::var("NO_PROXY").ok().as_deref(), None).into(),
        ));
        Ok(Self { home, cli, env })
    }
    fn command<'a>(&self, args: impl IntoIterator<Item = &'a str>) -> String {
        let flags = FLAGS
            .iter()
            .copied()
            .chain(args)
            .map(quote_powershell)
            .collect::<Vec<_>>()
            .join(" ");
        format!(
            "& {} {flags}",
            quote_powershell(&self.cli.to_string_lossy())
        )
    }
    fn auth_command(&self, action: Action) -> Command {
        let args: &[&str] = match action {
            Action::Status => &["login", "status"],
            Action::Login => &["login"],
            Action::Logout => &["logout"],
        };
        let mut cmd = Command::new("powershell.exe");
        cmd.env_clear()
            .envs(self.env.iter().cloned())
            .current_dir(&self.home)
            .args(["-NoLogo", "-NoProfile", "-NonInteractive", "-Command"])
            .arg(format!(
                "{}; exit $LASTEXITCODE",
                self.command(args.iter().copied())
            ));
        // The native browser sign-in uses its own local window. Closing that
        // window cancels the entire interactive flow including npm shims.
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            use windows_sys::Win32::System::Threading::{CREATE_NEW_CONSOLE, CREATE_NO_WINDOW};
            cmd.creation_flags(if action == Action::Login {
                CREATE_NEW_CONSOLE
            } else {
                CREATE_NO_WINDOW
            });
        }
        if action == Action::Status {
            cmd.stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped());
        } else if action == Action::Logout {
            cmd.stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null());
        }
        cmd
    }
    pub(super) fn status(&self) -> Result<Status, String> {
        let mut child = self
            .auth_command(Action::Status)
            .spawn()
            .map_err(|_| UNKNOWN)?;
        let deadline = Instant::now() + Duration::from_secs(12);
        loop {
            if child.try_wait().map_err(|_| UNKNOWN)?.is_some() {
                break;
            }
            if Instant::now() >= deadline {
                let _ = child.kill();
                let _ = child.wait();
                return Err(UNKNOWN.into());
            }
            std::thread::sleep(Duration::from_millis(40));
        }
        let result = child.wait_with_output().map_err(|_| UNKNOWN)?;
        status(result.status.success(), &result.stdout, &result.stderr)
    }
    fn terminal(
        &self,
        workspace: &Path,
        request: &StartTerminalRequest,
        source: Option<&Conversation>,
        root: &Path,
    ) -> Result<(CommandBuilder, String), String> {
        let mut shell = CommandBuilder::new("powershell.exe");
        shell.env_clear();
        for (key, value) in &self.env {
            shell.env(key, value);
        }
        shell.cwd(workspace);
        let mut args = vec![];
        if let Some(row) = source {
            args.extend(["resume".to_owned(), row.id.clone()]);
        }
        args.extend([
            "--cd".into(),
            workspace.display().to_string(),
            "--no-alt-screen".into(),
            "--no-daemon".into(),
        ]);
        args.extend(request.permission_mode.args("codex"));
        args.extend(reasoning::args(
            "codex",
            request.reasoning_effort.as_deref(),
        )?);
        args.extend(tools::apply(
            &root.join("tools/codex"),
            &self.home,
            "codex",
        )?);
        Ok((shell, self.command(args.iter().map(String::as_str))))
    }
}

fn status(success: bool, stdout: &[u8], stderr: &[u8]) -> Result<Status, String> {
    // Even a failed status check can echo part of a key. Reduce it to an
    // enum locally. Never return the raw process output to the frontend.
    for bytes in [stdout, stderr] {
        for line in String::from_utf8_lossy(bytes).lines().map(str::trim) {
            if success && line.eq_ignore_ascii_case("logged in using chatgpt") {
                return Ok(Status::SignedIn);
            }
            if !success && line.eq_ignore_ascii_case("not logged in") {
                return Ok(Status::SignedOut);
            }
        }
    }
    Err(UNKNOWN.into())
}

#[tauri::command]
pub(super) async fn official_codex_account(
    action: Action,
    app: tauri::AppHandle,
) -> Result<Status, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let _guard = ACCOUNT.try_lock().map_err(|_| BUSY)?;
        let state = app.state::<AppState>();
        let root = app
            .path()
            .app_config_dir()
            .map_err(|_| "无法读取工作台配置目录")?;
        let context = Context::new(&root)?;
        let status = context.status()?;
        if action == Action::Status
            || (action == Action::Login && status == Status::SignedIn)
            || (action == Action::Logout && status == Status::SignedOut)
        {
            return Ok(status);
        }
        if state
            .remote_sessions
            .lock()
            .map_err(|_| "无法确认会话状态")?
            .values()
            .any(|r| r["scope"] == "official" && r["running"] == true)
        {
            return Err("请先结束正在运行的 Codex 官方账号会话，再更改登录状态。".into());
        }
        if !context
            .auth_command(action)
            .status()
            .map_err(|_| "无法启动 Codex 账号操作")?
            .success()
        {
            return Err("账号操作已取消或未完成，请检查登录状态。".into());
        }
        let status = context.status()?;
        match (action, &status) {
            (Action::Login, Status::SignedIn) | (Action::Logout, Status::SignedOut) => Ok(status),
            _ => Err("登录状态未更新，请重新检查。".into()),
        }
    })
    .await
    .map_err(|_| "官方账号操作未完成".to_owned())?
}

fn validate(
    root: &Path,
    workspace: &Path,
    req: &StartTerminalRequest,
    source: Option<&Conversation>,
) -> Result<(), String> {
    if req.client != "codex" || req.profile_id != PROFILE {
        return Err("官方账号仅支持 Codex".into());
    }
    match (
        req.session_mode.as_str(),
        req.history_action.as_deref(),
        source,
    ) {
        ("new", None, None) if req.model.is_empty() => Ok(()),
        ("resume", Some("original"), Some(row))
            if row.scope == "official"
                && row.client == "codex"
                && row.home == root.join("codex").join(PROFILE)
                && row.profile_id == PROFILE
                && crate::history::same_workspace(workspace, Path::new(&row.workspace))
                && req.history_id.as_ref() == Some(&row.id)
                && req.history_ref.as_ref() == Some(&row.history_ref) =>
        {
            Ok(())
        }
        _ => Err("官方账号仅支持新建或按原配置恢复对应项目中的 Codex 对话。".into()),
    }
}

pub(super) fn launch(
    root: &Path,
    workspace: PathBuf,
    request: StartTerminalRequest,
    source: Option<Conversation>,
    app: tauri::AppHandle,
    state: &AppState,
    handoff: Option<crate::chat::Handoff>,
) -> Result<TerminalInfo, String> {
    validate(root, &workspace, &request, source.as_ref())?;
    let _guard = ACCOUNT.try_lock().map_err(|_| BUSY)?;
    let context = Context::new(root)?;
    if context.status()? != Status::SignedIn {
        return Err(LOGIN_REQUIRED.into());
    }
    if request.chat {
        return crate::chat::launch(root, &workspace, request, context, None, app, state);
    }
    let (shell, command) = context.terminal(&workspace, &request, source.as_ref(), root)?;
    let info = TerminalInfo {
        chat: false,
        id: uuid::Uuid::new_v4().to_string(),
        title: "Codex · 官方账号".into(),
        client: "codex".into(),
        model: source
            .as_ref()
            .map(|r| r.model.clone())
            .filter(|m| !m.is_empty())
            .unwrap_or("官方默认".into()),
        workspace: workspace.display().to_string(),
        scope: "official".into(),
        history_ref: request.history_ref,
    };
    let watch = Watch::new(
        context.home,
        workspace,
        source.as_ref().map(|r| r.id.as_str()),
        false,
    );
    if let Some(transfer) = handoff {
        transfer.stop(state, source.as_ref().ok_or("缺少原对话")?)?;
    }
    launch_terminal(shell, command, false, false, info, Some(watch), app, state)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    struct Fixture(PathBuf);
    impl Fixture {
        fn new() -> Self {
            let root = env::temp_dir().join(format!("codex-official-{}", uuid::Uuid::new_v4()));
            fs::create_dir_all(&root).unwrap();
            Self(root)
        }
        fn request(&self) -> StartTerminalRequest {
            serde_json::from_value(json!({
                "profile_id": PROFILE, "client":"codex", "workspace":self.0,
                "session_mode":"new", "model":""
            }))
            .unwrap()
        }
        fn context(&self) -> Context {
            let cli_dir = self.0.join("User's CLI");
            fs::create_dir_all(&cli_dir).unwrap();
            fs::write(cli_dir.join("codex.cmd"), "").unwrap();
            let home = private_home(&self.0).unwrap();
            Context {
                env: vec![("CODEX_HOME", home.as_os_str().to_owned())],
                home,
                cli: cli_path([cli_dir]).unwrap(),
            }
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn only_explicit_chatgpt_status_allows_start_and_output_is_never_returned() {
        assert_eq!(
            status(true, b"", b"warning\r\nLogged in using ChatGPT\r\n"),
            Ok(Status::SignedIn)
        );
        assert_eq!(
            status(false, b"Not logged in\n", b""),
            Ok(Status::SignedOut)
        );
        for (success, text) in [
            (true, "Logged in using an API key - fixture"),
            (false, "Logged in using ChatGPT"),
            (true, ""),
            (true, "Not logged in"),
        ] {
            assert_eq!(status(success, text.as_bytes(), b""), Err(UNKNOWN.into()));
        }
        assert_eq!(serde_json::to_value(Status::SignedIn).unwrap(), "signedIn");
        assert_eq!(
            serde_json::to_value(Status::SignedOut).unwrap(),
            "signedOut"
        );
    }

    #[test]
    fn account_and_terminal_use_same_private_home_and_provider_without_gateway_state() {
        let fixture = Fixture::new();
        let context = fixture.context();
        let config = context.home.join("config.toml");
        fs::write(&config, "# keep native preferences\n").unwrap();
        assert_eq!(private_home(&fixture.0).unwrap(), context.home);
        assert_eq!(
            fs::read_to_string(&config).unwrap(),
            "# keep native preferences\n"
        );
        for (action, suffix) in [
            (Action::Login, "'login'"),
            (Action::Status, "'login' 'status'"),
            (Action::Logout, "'logout'"),
        ] {
            let cmd = context.auth_command(action);
            assert_eq!(cmd.get_current_dir(), Some(context.home.as_path()));
            let args = cmd
                .get_args()
                .map(|x| x.to_string_lossy().into_owned())
                .collect::<Vec<_>>();
            assert!(args.iter().any(|a| a == "-NoProfile"));
            let script = args.last().unwrap();
            assert!(script.contains("User''s CLI") && script.contains("codex.cmd"));
            assert!(
                script.contains("forced_login_method=chatgpt")
                    && script.contains("cli_auth_credentials_store=file")
            );
            assert!(script.ends_with(&format!("{suffix}; exit $LASTEXITCODE")));
        }
        let req = fixture.request();
        validate(&fixture.0, &fixture.0, &req, None).unwrap();
        let (shell, script) = context
            .terminal(&fixture.0, &req, None, &fixture.0)
            .unwrap();
        assert_eq!(shell.get_env("CODEX_HOME"), Some(context.home.as_os_str()));
        for key in [
            "OPENAI_API_KEY",
            "OPENAI_BASE_URL",
            "CCH_API_KEY",
            "ANTHROPIC_API_KEY",
        ] {
            assert_eq!(shell.get_env(key), None);
        }
        assert!(script.contains("model_provider=openai") && script.contains("--no-daemon"));
        assert!(!script.contains("--model") && !script.contains("resume"));
    }

    #[cfg(unix)]
    #[test]
    fn linked_official_home_is_rejected() {
        let fixture = Fixture::new();
        let target = fixture.0.join("existing");
        fs::create_dir(&target).unwrap();
        fs::create_dir(fixture.0.join("codex")).unwrap();
        std::os::unix::fs::symlink(&target, fixture.0.join("codex").join(PROFILE)).unwrap();
        assert!(private_home(&fixture.0).is_err());
        assert!(!target.join("config.toml").exists());
    }

    #[test]
    fn official_history_resumes_only_in_the_matching_project_and_home() {
        let fixture = Fixture::new();
        let root = &fixture.0;
        let context = fixture.context();
        let folder = context.home.join("sessions/2026/12/14");
        fs::create_dir_all(&folder).unwrap();
        let id = uuid::Uuid::new_v4().to_string();
        let lines = [
            json!({"type":"session_meta", "payload":{"id":id, "cwd":root}}).to_string(),
            json!({"type":"event_msg", "payload":{"type":"user_message", "message":"official fixture"}}).to_string()
        ];
        fs::write(
            folder.join(format!("rollout-fixture-{id}.jsonl")),
            lines.join("\n"),
        )
        .unwrap();
        let rows = crate::history::scan_workspace(root, root);
        assert_eq!(rows.len(), 1);
        let row = &rows[0];
        assert_eq!(row.scope, "official");
        assert_eq!(row.profile_name, "Codex 官方账号");
        assert_eq!(row.profile_id, PROFILE);
        let mut request = fixture.request();
        request.session_mode = "resume".into();
        request.history_action = Some("original".into());
        request.history_id = Some(id.clone());
        request.history_ref = Some(row.history_ref.clone());
        validate(root, root, &request, Some(row)).unwrap();
        let (_, command) = context.terminal(root, &request, Some(row), root).unwrap();
        assert!(command.contains(&format!("'resume' '{id}'")));
        assert!(validate(root, &folder, &request, Some(row)).is_err());
        assert!(validate(&folder, root, &request, Some(row)).is_err());
        request.history_action = Some("fork".into());
        assert!(validate(root, root, &request, Some(row)).is_err());
        let mut req = fixture.request();
        req.model = "gateway-model".into();
        assert!(validate(root, root, &req, None).is_err());
        req.model.clear();
        req.client = "claude".into();
        assert!(validate(root, root, &req, None).is_err());
    }
}
