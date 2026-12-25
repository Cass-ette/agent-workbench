use crate::{AppState, TerminalInfo, launch_terminal};
use portable_pty::CommandBuilder;
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, Read},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
};
use tauri::State;
use uuid::Uuid;

fn validate_alias(alias: &str) -> Result<(), String> {
    if alias.len() > 253
        || !alias
            .as_bytes()
            .first()
            .is_some_and(u8::is_ascii_alphanumeric)
        || !alias
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"._-".contains(&c))
    {
        return Err("请填写一个系统 SSH 别名，不含命令、参数或用户名。".into());
    }
    Ok(())
}

fn system_dir() -> Result<PathBuf, String> {
    Ok(
        PathBuf::from(std::env::var_os("SystemRoot").ok_or("找不到 Windows 系统目录")?)
            .join("System32"),
    )
}

const ENV: &[&str] = &[
    "SystemRoot",
    "WINDIR",
    "USERPROFILE",
    "USERNAME",
    "TEMP",
    "TMP",
    "PATH",
    "HOMEDRIVE",
    "HOMEPATH",
    "ProgramData",
    "LOCALAPPDATA",
    "APPDATA",
    "SSH_AUTH_SOCK",
];

fn agent_command(project: &str, client: &str) -> Result<String, String> {
    if !matches!(client, "codex" | "claude" | "agy") {
        return Err("请选择远端客户端。".into());
    }
    if project.len() > 1024
        || project.chars().any(char::is_control)
        || project.contains('"')
        || !(project == "~" || project.starts_with("~/") || project.starts_with('/'))
    {
        return Err("请填写远端目录（~、~/项目或绝对路径），不含双引号。".into());
    }
    let path = project.replacen('~', ".", usize::from(project.starts_with('~')));
    Ok(format!(
        "cd '{}' && exec {client}",
        path.replace('\'', "'\\''")
    ))
}

#[tauri::command]
pub(super) fn start_ssh_terminal(
    alias: String,
    project: String,
    client: String,
    app: tauri::AppHandle,
    state: State<'_, AppState>,
) -> Result<TerminalInfo, String> {
    let closing = state
        .closing_for_update
        .lock()
        .map_err(|_| "终端状态不可用")?;
    if *closing {
        return Err("正在安装更新。".into());
    }
    validate_alias(&alias)?;
    let remote_command = agent_command(&project, &client)?;
    let system = system_dir()?;
    if !system.join("OpenSSH/ssh.exe").is_file() {
        return Err("请先安装 Windows OpenSSH 客户端。".into());
    }
    let mut shell = CommandBuilder::new(system.join("WindowsPowerShell/v1.0/powershell.exe"));
    shell.env_clear();
    for key in ENV {
        if let Some(value) = std::env::var_os(key) {
            shell.env(key, value);
        }
    }
    // Keep user data out of the PowerShell script, including Unicode quote characters.
    shell.env("AWB_SSH_HOST", &alias);
    shell.env("AWB_SSH_COMMAND", remote_command);
    let command = r"& ($env:SystemRoot + '\System32\OpenSSH\ssh.exe') -tt -a -x -S none -o ControlMaster=no -o ClearAllForwardings=yes -o PermitLocalCommand=no -o StrictHostKeyChecking=ask -o ServerAliveInterval=20 -o ServerAliveCountMax=3 -o ConnectTimeout=12 $env:AWB_SSH_HOST $env:AWB_SSH_COMMAND";
    let info = TerminalInfo {
        id: Uuid::new_v4().to_string(),
        title: format!("SSH · {alias} · {client}"),
        workspace: format!("{alias}:{project}"),
        client,
        model: "远端配置".into(),
        scope: "ssh".into(),
        chat: false,
        history_ref: None,
    };
    launch_terminal(shell, command.into(), false, false, info, None, app, &state)
}

#[derive(Default)]
pub(super) struct Bridge(Mutex<Option<Tunnel>>);

struct Tunnel {
    child: Child,
    alias: String,
    route: Uuid,
    ready: Arc<AtomicBool>,
}

impl Drop for Tunnel {
    fn drop(&mut self) {
        self.child.stdin.take();
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Bridge {
    pub(super) fn stop(&self) -> Result<(), String> {
        self.0.lock().map_err(|_| "中转状态不可用")?.take();
        Ok(())
    }
}

fn bridge_args(alias: &str, route: Uuid) -> Result<Vec<String>, String> {
    validate_alias(alias)?;
    let socket = format!("/tmp/awb-{route}.sock");
    let mut args: Vec<String> = [
        "-T",
        "-a",
        "-x",
        "-S",
        "none",
        "-o",
        "ControlMaster=no",
        "-o",
        "ServerAliveInterval=20",
        "-o",
        "ServerAliveCountMax=3",
        "-o",
        "ConnectTimeout=12",
        "-o",
        "PermitLocalCommand=no",
        "-o",
        "BatchMode=yes",
        "-o",
        "StrictHostKeyChecking=yes",
        "-o",
        "ExitOnForwardFailure=yes",
        "-R",
    ]
    .into_iter()
    .map(str::to_owned)
    .collect();
    args.push(format!("{socket}:127.0.0.1:22"));
    args.push(alias.into());
    args.push(format!("test -S {socket} && test ! -L {socket} && chmod 600 {socket} && \
        command -v nc >/dev/null && echo AWB_READY && cat >/dev/null; test -S {socket} && unlink {socket}"));
    Ok(args)
}

fn start(alias: String) -> Result<Tunnel, String> {
    let route = Uuid::new_v4();
    let mut command = Command::new(system_dir()?.join("OpenSSH/ssh.exe"));
    command
        .args(bridge_args(&alias, route)?)
        .env_clear()
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    for key in ENV {
        if let Some(value) = std::env::var_os(key) {
            command.env(key, value);
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(windows_sys::Win32::System::Threading::CREATE_NO_WINDOW);
    }
    let mut child = command
        .spawn()
        .map_err(|_| "无法启动 Windows OpenSSH，请检查客户端。")?;
    let output = child.stdout.take().ok_or("无法读取中转状态")?;
    let ready = Arc::new(AtomicBool::new(false));
    let signal = Arc::clone(&ready);
    std::thread::spawn(move || {
        let mut reader = BufReader::new(output);
        for line in (&mut reader).take(65536).lines().map_while(Result::ok) {
            if line == "AWB_READY" {
                signal.store(true, Ordering::Release);
                break;
            }
        }
        let _ = std::io::copy(&mut reader, &mut std::io::sink());
        signal.store(false, Ordering::Release);
    });
    Ok(Tunnel {
        child,
        alias,
        route,
        ready,
    })
}

#[tauri::command]
pub(super) fn ssh_bridge(
    action: String,
    alias: Option<String>,
    state: State<'_, AppState>,
) -> Result<Value, String> {
    let config = state.config.lock().map_err(|_| "配置不可用")?;
    let mut current = state.ssh_bridge.0.lock().map_err(|_| "中转状态不可用")?;
    if let Some(tunnel) = current.as_mut() {
        if tunnel
            .child
            .try_wait()
            .map_err(|_| "无法检查 SSH 进程")?
            .is_some()
        {
            current.take();
        }
    }
    match action.as_str() {
        "start" if !config.remote_enabled => return Err("请先允许 SSH 接续。".into()),
        "start" if current.is_none() => *current = Some(start(alias.ok_or("缺少 SSH 别名")?)?),
        "start" | "status" => (),
        "stop" => {
            current.take();
        }
        _ => return Err("未知中转操作。".into()),
    }
    Ok(match current.as_ref() {
        None => json!({"running":false}),
        Some(t) => json!({"running":true,"alias":t.alias,
            "route":t.ready.load(Ordering::Acquire).then(|| t.route.to_string())}),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn remote_cli_is_fixed_and_paths_are_literal() {
        assert_eq!(
            agent_command("~/a'b c", "codex").unwrap(),
            "cd './a'\\''b c' && exec codex"
        );
        assert_eq!(
            agent_command("/a/~", "agy").unwrap(),
            "cd '/a/~' && exec agy"
        );
        assert!(agent_command("/tmp\npwd", "claude").is_err());
        assert!(agent_command("~", "unknown").is_err());
    }

    #[test]
    fn only_private_socket_to_local_ssh_is_requested() {
        let route = Uuid::new_v4();
        let args = bridge_args("lab", route).unwrap();
        let index = args.iter().position(|arg| arg == "-R").unwrap();
        assert_eq!(
            args[index + 1],
            format!("/tmp/awb-{route}.sock:127.0.0.1:22")
        );
        assert_eq!(args[index + 2], "lab");
        assert!(args.iter().any(|arg| arg == "StrictHostKeyChecking=yes"));
        for bad in ["", "-o", "s lab", "lab\n", "user@host"] {
            assert!(bridge_args(bad, route).is_err());
        }
    }
}
