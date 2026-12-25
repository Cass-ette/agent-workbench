//! A private stdio channel, independent of the optional SSH listener.
use crate::AppState;
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    io::{BufRead, BufReader, Write},
    process::{Child, Command, Stdio},
    sync::Mutex,
    thread,
};
use tauri::{AppHandle, Manager};

#[derive(Default)]
pub struct Relay(Mutex<Option<Host>>);

struct Host {
    child: Child,
    status: Value,
    controllers: HashSet<String>,
}

impl Host {
    fn send(&mut self, line: &str) -> Result<(), String> {
        writeln!(self.child.stdin.as_mut().ok_or("接续程序已退出")?, "{line}")
            .map_err(|_| "接续程序已断开".into())
    }

    fn stop(mut self, app: &AppHandle) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let state = app.state::<AppState>();
        for id in self.controllers {
            if let Ok(chats) = state.chats.lock() {
                for chat in chats.values() {
                    chat.detach(&id);
                }
            }
            if let Ok(outputs) = state.remote_output.lock() {
                for output in outputs.values() {
                    if let Ok(mut replay) = output.lock() {
                        replay.detach(&id);
                    }
                }
            }
        }
    }
}

fn start(app: AppHandle) -> Result<Host, String> {
    let root = app
        .path()
        .resource_dir()
        .map_err(|_| "找不到应用资源")?
        .join("relay");
    let home = app.path().home_dir().map_err(|_| "找不到当前电脑账号")?;
    if !home.join(".agent-workbench/host.json").is_file() {
        return Err(
            "缺少 %USERPROFILE%\\.agent-workbench\\host.json。请先按说明配置个人中继。".into(),
        );
    }
    let mut command = Command::new(root.join("node.exe"));
    command
        .current_dir(&root)
        .arg(root.join("host.js"))
        .arg("--managed")
        .env_clear()
        .env("WORKBENCH_HOME", home.join(".agent-workbench"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    for name in ["SystemRoot", "USERPROFILE", "TEMP", "TMP"] {
        if let Some(value) = std::env::var_os(name) {
            command.env(name, value);
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(windows_sys::Win32::System::Threading::CREATE_NO_WINDOW);
    }
    let mut child = command
        .spawn()
        .map_err(|_| "无法启动接续程序，请使用完整桌面安装包。")?;
    let output = child.stdout.take().ok_or("接续程序已退出")?;
    let pid = child.id();
    thread::spawn(move || {
        let service = app.state::<Relay>();
        for line in BufReader::new(output).lines().map_while(Result::ok) {
            let Ok(message) = serde_json::from_str::<Value>(&line) else {
                break;
            };
            let Ok(mut current) = service.0.lock() else {
                break;
            };
            let Some(host) = current.as_mut().filter(|h| h.child.id() == pid) else {
                return;
            };
            if let Some(status) = message.get("state") {
                host.status = status.clone();
                continue;
            }
            let request = &message["payload"];
            let Some(client) = request["client_id"].as_str() else {
                break;
            };
            let op = request["op"].as_str().unwrap_or_default();
            if !matches!(
                op,
                "state" | "attach" | "detach" | "output" | "input" | "chat"
            ) {
                break;
            }
            if op == "attach" || request["action"] == "claim" {
                host.controllers.insert(client.into());
            }
            if op == "detach" || request["action"] == "release" {
                host.controllers.remove(client);
            }
            let response = match crate::remote::operation(&app, request.clone()) {
                Ok(value) => json!({"ok":true, "value":value}),
                Err(_) => json!({"ok":false}),
            };
            let reply = json!({"rpc": message["rpc"], "response":response});
            if host.send(&reply.to_string()).is_err() {
                break;
            }
        }
        if let Ok(mut current) = service.0.lock() {
            if current.as_ref().is_some_and(|host| host.child.id() == pid) {
                if let Some(host) = current.take() {
                    host.stop(&app);
                }
            }
        }
    });
    Ok(Host {
        child,
        status: Value::Null,
        controllers: HashSet::new(),
    })
}

impl Relay {
    pub(super) fn phone_status(&self) -> Option<Value> {
        self.0.lock().ok()?.as_ref()?.status.get("phone").cloned()
    }

    pub(super) fn phone_request(&self, request: &Value) -> Result<Value, String> {
        let mut current = self.0.lock().map_err(|_| "接续服务状态不可用")?;
        let host = current.as_mut().ok_or("请先开启 Remote Control")?;
        let phone = &host.status["phone"];
        if !phone.is_object() || phone["hostId"] != request["hostId"] || phone["origin"] != request["origin"]
            || !matches!(request["action"].as_str(), Some("enroll" | "view" | "control" | "deny")) {
            return Err("请重新连接并核对验证器状态。".into());
        }
        let mut fields = json!({});
        for key in ["action", "hostId", "origin", "key", "nonce", "signature", "id"] {
            if let Some(value) = request.get(key) { fields[key] = value.clone(); }
        }
        let message = json!({"phoneRequest":fields}).to_string();
        if message.len() > 2048 { return Err("验证请求过大。".into()); }
        host.send(&message)?;
        Ok(json!({"submitted":true}))
    }
}

fn device_command(action: &str, id: &str) -> Result<String, String> {
    if !matches!(action, "view" | "control" | "revoke" | "phone-accept" | "phone-reject" | "phone-remove")
        || id.len() != 20
        || !id.bytes().all(|b| b.is_ascii_hexdigit())
    {
        return Err("设备指纹或操作无效".into());
    }
    Ok([action, id].join(" "))
}

#[tauri::command]
pub fn remote_control(
    app: AppHandle,
    service: tauri::State<'_, Relay>,
    action: String,
    id: Option<String>,
) -> Result<Value, String> {
    let mut current = service.0.lock().map_err(|_| "接续服务状态不可用")?;
    match action.as_str() {
        "start" => {
            if current.is_none() {
                *current = Some(start(app)?);
            }
        }
        "stop" => {
            if let Some(host) = current.take() {
                host.stop(&app);
            }
        }
        "status" => (),
        action => {
            let host = current.as_mut().ok_or("请先开启 Remote Control")?;
            if action == "invite" {
                host.send(action)?;
            } else {
                host.send(&device_command(action, id.as_deref().unwrap_or_default())?)?;
            }
        }
    }
    Ok(json!({"running": current.is_some(), "status": current.as_ref().map(|host| &host.status)}))
}

#[test]
fn approvals_are_single_commands() {
    let id = "abcdef1234567890abcd";
    assert!(device_command("view", id).is_ok());
    assert!(device_command("phone-accept", id).is_ok());
    assert!(device_command("phone-remove", id).is_ok());
    assert!(device_command("enroll", id).is_err());
    assert!(device_command("control\nquit", id).is_err());
    assert!(device_command("revoke", "abcdef1234567890abc\n").is_err());
}
